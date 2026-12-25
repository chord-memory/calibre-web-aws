#!/usr/bin/env bash
set -euo pipefail

TARGET=$1
INSTANCE_ID=$2

ssm_output() {
  local COMMAND_ID=$1

  STDOUT=$(aws ssm get-command-invocation \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID" \
    --query "StandardOutputContent" \
    --output text)

  STDERR=$(aws ssm get-command-invocation \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID" \
    --query "StandardErrorContent" \
    --output text)

  echo "------ STDOUT ------"
  echo "${STDOUT}"
  echo "------ STDERR ------"
  echo "${STDERR}"
}

ssm_result() {
  local COMMAND_ID=$1
  local RETCODE=$2
  local EXIT_ON_FAIL=$3

  if [[ "$RETCODE" -eq 0 || "$EXIT_ON_FAIL" -eq 0 ]]; then
    echo "[$COMMAND_ID] Success"
    ssm_output $COMMAND_ID
  else
    echo "[$COMMAND_ID] Failed: exit code $RETCODE"
    ssm_output $COMMAND_ID
    exit 1
  fi
}

run_ssm() {
  local COMMAND="$1"
  local MASKED_CMD="${2:-}"
  local EXIT_ON_FAIL="${3:-1}"

  PARAMS_JSON=$(jq -cn --arg cmd "$COMMAND" '{commands: [$cmd]}')

  COMMAND_ID=$(aws ssm send-command \
    --instance-ids "$INSTANCE_ID" \
    --document-name "AWS-RunShellScript" \
    --parameters "$PARAMS_JSON" \
    --query "Command.CommandId" \
    --output text)

  echo "[$COMMAND_ID] Executing command: ${MASKED_CMD:-$COMMAND}"
  echo "[$COMMAND_ID] Waiting for completion"

  aws ssm wait command-executed \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID" >/dev/null 2>&1 || true

  RETCODE=$(aws ssm get-command-invocation \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID" \
    --query "ResponseCode")

  ssm_result $COMMAND_ID $RETCODE $EXIT_ON_FAIL
  return $RETCODE
}

file_exists() {
  local FILE_PATH="$1"
  # Do no allow script to exit 1 if file does not exist
  run_ssm "sudo -u ubuntu test -f $FILE_PATH" "" 0
  # run_ssm still returns 0/1 for exists/does not exist
  return $?
}

if [[ "$TARGET" == "library" ]]; then
  LOCAL_PATH="~/calibre-library"
  read -p "Local path [$LOCAL_PATH]: " INPUT_PATH
  LOCAL_PATH=${INPUT_PATH:-$LOCAL_PATH}
  # Expand leading ~ if present
  LOCAL_PATH="${LOCAL_PATH/#~/$HOME}"

  S3_PATH=s3://cweb-library
  EC2_PATH=/srv/library

  echo "Syncing local library to s3 bucket ..."
  aws s3 sync $LOCAL_PATH $S3_PATH --exclude ".*"

  echo "Stopping calibre-web ..."
  run_ssm "sudo docker stop calibre-web"

  echo "Syncing s3 library to ebs ..."
  run_ssm "sudo -u ubuntu aws s3 sync $S3_PATH $EC2_PATH --exact-timestamps"

  echo "Starting calibre-web ..."
  run_ssm "sudo docker start calibre-web"

  echo "Library sync complete."

elif [[ "$TARGET" == "ingest" ]]; then
  LOCAL_PATH="~/calibre-ingest"
  read -p "Local path [$LOCAL_PATH]: " INPUT_PATH
  LOCAL_PATH=${INPUT_PATH:-$LOCAL_PATH}
  # Expand leading ~ if present
  LOCAL_PATH="${LOCAL_PATH/#~/$HOME}"

  S3_PATH=s3://cweb-ingest
  EC2_PATH=/srv/ingest

  echo "Syncing local ingest dir to s3 bucket ..."
  aws s3 sync $LOCAL_PATH $S3_PATH --exclude ".*" --delete

  echo "Syncing s3 ingest bucket to ebs ..."
  run_ssm "sudo -u ubuntu aws s3 sync $S3_PATH $EC2_PATH --exact-timestamps"

  echo "Ingest sync complete."

elif [[ "$TARGET" == "config" ]]; then
  LOCAL_DIR=./local/config
  read -p "Local config directory [$LOCAL_DIR]: " INPUT_PATH
  LOCAL_DIR=${INPUT_PATH:-$LOCAL_DIR}

  if [[ ! -f "$LOCAL_DIR/app.db" ]]; then
    echo "Local app.db not found: $LOCAL_DIR/app.db"
    exit 1
  fi
  if [[ ! -f "$LOCAL_DIR/.key" ]]; then
    echo "Local encryption key not found: $LOCAL_DIR/.key"
    exit 1
  fi

  CONFIG_FILES=(app.db .key)
  if [[ -f "$LOCAL_DIR/cwa.db" ]]; then
    CONFIG_FILES+=(cwa.db)
  fi

  ADMIN_USER=admin
  read -p "Admin user [$ADMIN_USER]: " INPUT_USER
  ADMIN_USER=${INPUT_USER:-$ADMIN_USER}

  for FILE in "${CONFIG_FILES[@]}"; do
    EC2_BACKUP_PATH="/srv/config/$FILE.bak"
    echo "Checking for $FILE backup ..."
    if file_exists "$EC2_BACKUP_PATH"; then
      read -p "Backup exists for $FILE. Overwrite it? [y/N]: " CONFIRM
      if [[ "$CONFIRM" != "y" ]]; then
          echo "Aborting."
          exit 0
      fi
    else
      echo "No backup found for $FILE. Continuing."
    fi
  done

  CONFIG_BUCKET_NAME=cweb-config
  CONFIG_BUCKET_PATH="s3://$CONFIG_BUCKET_NAME"

  if ! aws s3api head-bucket --bucket $CONFIG_BUCKET_NAME >/dev/null 2>&1; then
    echo "Making temporary config bucket ..."
    aws s3 mb $CONFIG_BUCKET_PATH
  fi

  echo "Stopping local calibre-web ..."
  docker stop calibre-web

  echo "Syncing local config to s3 bucket ..."
  for FILE in "${CONFIG_FILES[@]}"; do
    aws s3 cp "$LOCAL_DIR/$FILE" "$CONFIG_BUCKET_PATH/$FILE"
  done

  echo "Generating pre-signed URLs ..."
  PRESIGNED_URLS=()
  for FILE in "${CONFIG_FILES[@]}"; do
    PRESIGNED_URL=$(aws s3 presign "$CONFIG_BUCKET_PATH/$FILE" --expires-in 600)
    PRESIGNED_URLS+=("$PRESIGNED_URL")
  done

  echo "Stopping calibre-web ..."
  run_ssm "sudo docker stop calibre-web"

  echo "Backing up current config ..."
  for FILE in "${CONFIG_FILES[@]}"; do
    EC2_FILE="/srv/config/$FILE"
    run_ssm "if sudo -u ubuntu test -f '$EC2_FILE'; then sudo -u ubuntu cp -p '$EC2_FILE' '$EC2_FILE.bak'; fi"
  done

  echo "Downloading config from s3 ..."
  for I in "${!CONFIG_FILES[@]}"; do
    EC2_FILE="/srv/config/${CONFIG_FILES[$I]}"
    DOWNLOAD_COMMAND="sudo wget -q \"${PRESIGNED_URLS[$I]}\" -O '$EC2_FILE' && sudo chown 1000:1000 '$EC2_FILE'"
    if [[ "${CONFIG_FILES[$I]}" == ".key" ]]; then
      DOWNLOAD_COMMAND+=" && sudo chmod 600 '$EC2_FILE'"
    fi
    run_ssm "$DOWNLOAD_COMMAND" "sudo wget [pre-signed URL] -O '$EC2_FILE'"
  done

  echo "Checking synced admin credentials ..."
  ADMIN_CHECK='import sqlite3, sys; from werkzeug.security import check_password_hash; row=sqlite3.connect("/config/app.db").execute("SELECT password FROM user WHERE lower(name)=lower(?)", (sys.argv[1],)).fetchone(); print("missing" if row is None else "default" if check_password_hash(row[0], "admin123") else "changed")'
  run_ssm "cd /srv/cweb-setup && sudo docker-compose run --no-deps --rm --entrypoint python3 calibre-web -c $(printf '%q' "$ADMIN_CHECK") $(printf '%q' "$ADMIN_USER")"
  ADMIN_PASSWORD_CHECK=$(aws ssm get-command-invocation \
    --command-id "$COMMAND_ID" \
    --instance-id "$INSTANCE_ID" \
    --query "StandardOutputContent" \
    --output text)

  case "${ADMIN_PASSWORD_CHECK##*$'\n'}" in
    default)
      ADMIN_PASS=
      while [[ -z "$ADMIN_PASS" ]]; do
        read -rsp "New admin password: " ADMIN_PASS
        echo
      done
      echo "Setting admin credentials ..."
      BASE_CMD="cd /srv/cweb-setup && sudo docker-compose run --no-deps --rm calibre-web python3 /app/calibre-web-automated/cps.py -p /config/app.db -s"
      run_ssm "$BASE_CMD $(printf '%q' "$ADMIN_USER:$ADMIN_PASS")" "$BASE_CMD [redacted]"
      ;;
    missing)
      echo "No '$ADMIN_USER' user exists; skipping password reset."
      ;;
    changed)
      echo "The '$ADMIN_USER' password is already customized; preserving it."
      ;;
    *)
      echo "Could not determine the '$ADMIN_USER' password state."
      exit 1
      ;;
  esac

  echo "Starting calibre-web ..."
  run_ssm "sudo docker start calibre-web"

  echo "Removing temporary config bucket ..."
  aws s3 rm $CONFIG_BUCKET_PATH --recursive
  aws s3 rb $CONFIG_BUCKET_PATH

  echo "Config sync complete."
elif [[ "$TARGET" == "deploy" ]]; then
  SETUP_BUCKET=cweb-setup
  SETUP_DIR=/srv/cweb-setup
  COMPOSE_FILE="$SETUP_DIR/docker-compose.yml"
  S3_COMPOSE_FILE="s3://$SETUP_BUCKET/docker-compose.yml"
  CWA_SERVICE=calibre-web

  DEPLOY_COMMAND="aws s3 cp $S3_COMPOSE_FILE $COMPOSE_FILE \
    && cd $SETUP_DIR \
    && docker-compose pull $CWA_SERVICE \
    && docker-compose up -d --force-recreate $CWA_SERVICE"

  echo "Updating Calibre-Web-Automated container ..."
  run_ssm "$DEPLOY_COMMAND"

  echo "Calibre-Web-Automated deployment complete."
else
  echo "Usage: sync.sh [library|ingest|config|deploy] <instance-id>"
  exit 1
fi

#!/bin/bash
set -euo pipefail

# -------------------------
# Install updates + Docker
# -------------------------
apt-get update -y
apt-get install -y docker.io docker-compose awscli sqlite3

systemctl enable --now docker

# -------------------------
# Format + mount EBS volumes
# -------------------------
CONFIG_VOLUME_ID="${config_vol_nodash}"
INGEST_VOLUME_ID="${ingest_vol_nodash}"
LIBRARY_VOLUME_ID="${lib_vol_nodash}"

CONFIG_MOUNT=/srv/config
INGEST_MOUNT=/srv/ingest
LIBRARY_MOUNT=/srv/library

mount_volume() {
    local VOL_ID=$1
    local MOUNT=$2

    DEVICE=$(readlink -f "/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_$VOL_ID")

    # Only format if no filesystem exists
    if ! blkid $DEVICE; then
        mkfs -t ext4 $DEVICE
    fi

    mkdir -p $MOUNT

    DEVICE_UUID=$(blkid -s UUID -o value $DEVICE)

    FSTAB="UUID=$DEVICE_UUID $MOUNT ext4 defaults,nofail 0 2"

    grep -qxF "$FSTAB" || echo "$FSTAB" >> /etc/fstab
}

mount_volume $CONFIG_VOLUME_ID $CONFIG_MOUNT
mount_volume $INGEST_VOLUME_ID $INGEST_MOUNT
mount_volume $LIBRARY_VOLUME_ID $LIBRARY_MOUNT

mount -a

chown -R 1000:1000 $CONFIG_MOUNT
chown -R 1000:1000 $INGEST_MOUNT
chown -R 1000:1000 $LIBRARY_MOUNT

# -------------------------
# Pull cweb setup files from S3
# -------------------------
SETUP_MOUNT=/srv/cweb-setup

mkdir -p $SETUP_MOUNT
aws s3 sync s3://${setup_bucket} $SETUP_MOUNT

cd $SETUP_MOUNT

# -------------------------
# Set initial Calibre-Web admin password
# -------------------------
CONFIG_DB="$CONFIG_MOUNT/app.db"
if [ ! -e "$CONFIG_DB" ]; then
    docker-compose run --rm calibre-web bash -c "python3 /app/calibre-web-automated/cps.py -p /config/app.db -s ${admin_user}:${admin_pass}"
else
    ADMIN_PASSWORD_CHECK=$(docker-compose run --no-deps --rm --entrypoint python3 calibre-web -c 'import sqlite3, sys; from werkzeug.security import check_password_hash; row=sqlite3.connect("/config/app.db").execute("SELECT password FROM user WHERE lower(name)=lower(?)", (sys.argv[1],)).fetchone(); print("missing" if row is None else "default" if check_password_hash(row[0], "admin123") else "changed")' "${admin_user}")
    ADMIN_PASSWORD_STATE="$${ADMIN_PASSWORD_CHECK##*$'\n'}"
    case "$ADMIN_PASSWORD_STATE" in
        default)
            docker-compose run --rm calibre-web bash -c "python3 /app/calibre-web-automated/cps.py -p /config/app.db -s ${admin_user}:${admin_pass}"
            ;;
        missing)
            echo "No '${admin_user}' user exists; skipping password reset."
            ;;
        changed)
            echo "The '${admin_user}' password is already customized; preserving it."
            ;;
        *)
            echo "Could not determine the '${admin_user}' password state: $ADMIN_PASSWORD_STATE"
            exit 1
            ;;
    esac
fi

# -------------------------
# Start services
# -------------------------
docker-compose up -d

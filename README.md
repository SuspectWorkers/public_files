sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/bbr.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/dockerauto.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/install-podman.sh)" _ myuser

bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/enable-podman-user.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/hawser.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/autoupdate.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/check-emmc.sh)"

sudo USE_ZSWAP=true ZSWAP_COMPRESSOR=zstd ZSWAP_MAX_POOL_PERCENT=20 bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/optimize-emmc.sh)"

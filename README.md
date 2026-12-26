sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/bbr.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/dockerauto.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/install-podman.sh)" _ myuser

bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/enable-podman-user.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/hawser.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/autoupdate.sh)"

sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/check-emmc.sh)"

# авто-режим с вопросами (rk3318-box -> zram/Armbian, chromebook-server -> zram/generator)
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/optimize-emmc.sh)"

# без вопросов, все дефолты "да"
sudo ASSUME_YES=true bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/optimize-emmc.sh)"

# принудительно (например, старый вызов с zswap больше не нужен)
sudo MEMORY_COMPRESSION=zswap bash -c "$(curl -fsSL https://raw.githubusercontent.com/SuspectWorkers/public_files/refs/heads/main/optimize-emmc.sh)"

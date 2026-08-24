#!/bin/bash
set -e

echo "==> 1. Syncing time via NTP..."
timedatectl set-ntp true
sed -i 's/#NTP=/NTP=time.google.com/' /etc/systemd/timesyncd.conf
sed -i 's/#FallbackNTP=/FallbackNTP=/' /etc/systemd/timesyncd.conf
systemctl restart systemd-timesyncd

echo "==> 2. Updating keyring..."
pacman -Sy --noconfirm archlinux-keyring

# --- Interactive Prompts ---
echo ""
echo "=== Select target disk ==="
lsblk -d -n -o NAME,SIZE,MODEL | grep -v "loop"
echo ""
read -p "Enter disk name (e.g. nvme0n1 or sda): " DISK_NAME
DISK="/dev/$DISK_NAME"

if [ ! -b "$DISK" ]; then
    echo "Error: Device $DISK does not exist!"
    exit 1
fi

read -p "Enter hostname [arch-workstation]: " HOSTNAME
HOSTNAME=${HOSTNAME:-arch-workstation}

read -p "Enter username: " USERNAME
if [ -z "$USERNAME" ]; then
    echo "Error: Username cannot be empty!"
    exit 1
fi

read -s -p "Enter password: " PASSWORD
echo ""
read -s -p "Confirm password: " PASSWORD_CONFIRM
echo ""

if [ "$PASSWORD" != "$PASSWORD_CONFIRM" ]; then
    echo "Error: Passwords do not match!"
    exit 1
fi

echo ""
echo "=== Choose Desktop Environment ==="
echo "1) GNOME"
echo "2) KDE Plasma"
read -p "Select option (1 or 2) [1]: " DE_CHOICE
DE_CHOICE=${DE_CHOICE:-1}

if [ "$DE_CHOICE" == "1" ]; then
    DE_TYPE="gnome"
elif [ "$DE_CHOICE" == "2" ]; then
    DE_TYPE="kde"
else
    echo "Error: Invalid choice!"
    exit 1
fi

echo ""
echo "=== Choose Swap Type ==="
echo "1) zRAM (Recommended - 50% of RAM size, compressed)"
echo "2) Btrfs Swap File (4GB file on disk)"
echo "3) None"
read -p "Select option (1-3) [1]: " SWAP_CHOICE
SWAP_CHOICE=${SWAP_CHOICE:-1}

echo ""
read -p "WARNING: $DISK will be completely erased. Continue? (y/N): " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Aborted."
    exit 1
fi

echo "==> 3. Partitioning and formatting..."
sgdisk -Z $DISK
sgdisk -n 1:0:+512M -t 1:ef00 $DISK
sgdisk -n 2:0:0     -t 2:8300 $DISK

if [[ $DISK == *"nvme"* ]]; then
    BOOT_PART="${DISK}p1"
    ROOT_PART="${DISK}p2"
else
    BOOT_PART="${DISK}1"
    ROOT_PART="${DISK}2"
fi

mkfs.vfat -F32 $BOOT_PART
mkfs.btrfs -f $ROOT_PART

echo "==> 4. Creating Btrfs subvolumes..."
mount $ROOT_PART /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@log
btrfs subvolume create /mnt/@pkg
if [ "$SWAP_CHOICE" == "2" ]; then
    btrfs subvolume create /mnt/@swap
fi
umount /mnt

MOUNT_OPTS="noatime,compress=zstd:1,space_cache=v2,subvol="
mount -o ${MOUNT_OPTS}@ $ROOT_PART /mnt
mkdir -p /mnt/{boot,home,var/log,var/cache/pacman/pkg}
mount -o ${MOUNT_OPTS}@home $ROOT_PART /mnt/home
mount -o ${MOUNT_OPTS}@log $ROOT_PART /mnt/var/log
mount -o ${MOUNT_OPTS}@pkg $ROOT_PART /mnt/var/cache/pacman/pkg
mount $BOOT_PART /mnt/boot

if [ "$SWAP_CHOICE" == "2" ]; then
    echo "==> Setting up Btrfs Swap file..."
    mkdir -p /mnt/swap
    mount -o noatime,nodatacow,subvol=@swap $ROOT_PART /mnt/swap
    btrfs filesystem mkswap -s 4G /mnt/swap/swapfile
    swapon /mnt/swap/swapfile
fi

echo "==> 5. Installing base system..."
pacstrap /mnt base base-devel linux linux-firmware btrfs-progs nano git sudo NetworkManager

echo "==> 6. Generating fstab..."
genfstab -U /mnt >> /mnt/etc/fstab

echo "==> 7. Chroot configuration..."
arch-chroot /mnt /bin/bash <<EOF
ln -sf /usr/share/zoneinfo/Europe/Kyiv /etc/localtime
hwclock --systohc
echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "$HOSTNAME" > /etc/hostname

echo "$USERNAME ALL=(ALL:ALL) ALL" > /etc/sudoers.d/$USERNAME

useradd -m -g users -G wheel,storage,power -s /bin/bash $USERNAME
echo "$USERNAME:$PASSWORD" | chpasswd
echo "root:$PASSWORD" | chpasswd

# Configure zRAM if chosen
if [ "$SWAP_CHOICE" == "1" ]; then
    pacman -S --noconfirm zram-generator
    cat <<ZRAMCONF > /etc/systemd/zram-generator.conf
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
ZRAMCONF
fi

systemctl enable NetworkManager
bootctl install

cat <<BOOTCONF > /boot/loader/loader.conf
default arch.conf
timeout 3
console-mode max
BOOTCONF

cat <<ENTRYCONF > /boot/loader/entries/arch.conf
title   Arch Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=PARTUUID=\$(blkid -s PARTUUID -o value $ROOT_PART) rootflags=subvol=@ rw zswap.enabled=0
ENTRYCONF

# --- Setup First-Login Post-Install Trigger ---
cat << POSTSCRIPT > /home/$USERNAME/setup.sh
#!/bin/bash
set -e

sed -i '/setup.sh/d' ~/.bashrc

echo "==> 1. Installing yay..."
cd ~
git clone https://aur.archlinux.org/yay.git
cd yay
makepkg -si --noconfirm
cd ~ && rm -rf yay

echo "==> 2. Installing Desktop Environment ($DE_TYPE), Firefox and system packages..."
if [ "$DE_TYPE" == "gnome" ]; then
    sudo pacman -S --noconfirm gnome gnome-tweaks gdm
    DM_SERVICE="gdm"
elif [ "$DE_TYPE" == "kde" ]; then
    sudo pacman -S --noconfirm plasma-desktop kde-applications sddm
    DM_SERVICE="sddm"
fi

sudo pacman -S --noconfirm \
    firefox xorg-xwayland \
    pipewire pipewire-pulse pipewire-alsa wireplumber \
    ffmpegthumbnailer gst-plugins-good fastfetch

echo "==> 3. Installing AUR software..."
if [ "$DE_TYPE" == "gnome" ]; then
    yay -S --noconfirm cliphist gnome-shell-extension-appindicator
elif [ "$DE_TYPE" == "kde" ]; then
    yay -S --noconfirm cliphist
fi

echo "==> 4. Enabling Display Manager (\$DM_SERVICE)..."
sudo systemctl enable \$DM_SERVICE

echo "==> Post-installation complete! Starting graphical environment..."
rm -- "\$0"
sudo systemctl start \$DM_SERVICE
POSTSCRIPT

chmod +x /home/$USERNAME/setup.sh
chown $USERNAME:users /home/$USERNAME/setup.sh

echo '[ -f ~/setup.sh ] && ~/setup.sh' >> /home/$USERNAME/.bashrc

EOF

echo "==> Installation finished! Rebooting system..."
umount -R /mnt
reboot

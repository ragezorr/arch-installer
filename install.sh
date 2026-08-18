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
umount /mnt

MOUNT_OPTS="noatime,compress=zstd:1,space_cache=v2,subvol="
mount -o ${MOUNT_OPTS}@ $ROOT_PART /mnt
mkdir -p /mnt/{boot,home,var/log,var/cache/pacman/pkg}
mount -o ${MOUNT_OPTS}@home $ROOT_PART /mnt/home
mount -o ${MOUNT_OPTS}@log $ROOT_PART /mnt/var/log
mount -o ${MOUNT_OPTS}@pkg $ROOT_PART /mnt/var/cache/pacman/pkg
mount $BOOT_PART /mnt/boot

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
options root=PARTUUID=$(blkid -s PARTUUID -o value $ROOT_PART) rootflags=subvol=@ rw zswap.enabled=0
ENTRYCONF

# --- Setup First-Login Post-Install Trigger ---
cat << 'POSTSCRIPT' > /home/$USERNAME/setup.sh
#!/bin/bash
set -e

# Remove self-trigger from .bashrc
sed -i '/setup.sh/d' ~/.bashrc

echo "==> 1. Installing yay..."
cd ~
git clone https://aur.archlinux.org/yay.git
cd yay
makepkg -si --noconfirm
cd ~ && rm -rf yay

echo "==> 2. Installing GNOME desktop, Firefox and system packages..."
sudo pacman -S --noconfirm \
    gnome gnome-tweaks firefox \
    xorg-xwayland \
    pipewire pipewire-pulse pipewire-alsa wireplumber \
    ffmpegthumbnailer gst-plugins-good \
    fastfetch

echo "==> 3. Installing AUR software..."
yay -S --noconfirm cliphist gnome-shell-extension-appindicator

echo "==> 4. Enabling GDM service..."
sudo systemctl enable gdm

echo "==> Post-installation complete! Starting GNOME..."
rm -- "$0"
sudo systemctl start gdm
POSTSCRIPT

chmod +x /home/$USERNAME/setup.sh
chown $USERNAME:users /home/$USERNAME/setup.sh

# Inject trigger into user's .bashrc
echo '[ -f ~/setup.sh ] && ~/setup.sh' >> /home/$USERNAME/.bashrc

EOF

echo "==> Installation finished! Rebooting system..."
umount -R /mnt
reboot

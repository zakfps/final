#!/bin/bash
# install-god-full-auto.sh
# Fully automated Arch Linux God Install
# WARNING: This will wipe the largest internal disk

set -euo pipefail
IFS=$'\n\t'

# ----------- CONFIG (hardcoded) -----------
USERNAME="user"
PASSWORD="1212"
HOSTNAME="arch-god"
TIMEZONE="America/Chicago"

# Packages
PACMAN_BASE=(base linux linux-firmware linux-headers base-devel)
PACMAN_CORE=(sudo vim nano git wget curl tmux htop neofetch fastfetch bash-completion ufw fail2ban gptfdisk)
PACMAN_NETWORK=(NetworkManager iwd wpa_supplicant wireguard-tools iproute2)
PACMAN_DESKTOP=(plasma kde-applications sddm xorg xorg-xinit)
PACMAN_EXTRA=(brave libreoffice-fresh spectacle gwenview)

# Dotfile repos
DOTFILE_REPOS=(
"https://github.com/ohmyzsh/ohmyzsh.git"
"https://github.com/mathiasbynens/dotfiles.git"
)

# ---------------- FUNCTIONS ----------------

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "Must run as root"
    exit 1
  fi
}

detect_disk() {
  # Auto-select largest non-USB internal disk
  TARGET_DISK=$(lsblk -d -o NAME,SIZE,TYPE,RM | awk '$3=="disk" && $4==0 {print "/dev/"$1, $2}' | sort -k2 -hr | head -n1 | awk '{print $1}')
}

wipe_and_partition() {
  sgdisk --zap-all "$TARGET_DISK"
  wipefs -a "$TARGET_DISK"
  if [ -d /sys/firmware/efi ]; then
    parted -s "$TARGET_DISK" mklabel gpt \
      mkpart primary fat32 1MiB 513MiB set 1 boot on \
      mkpart primary ext4 513MiB 100%
    EFI_PART="${TARGET_DISK}p1"
    ROOT_PART="${TARGET_DISK}p2"
    mkfs.fat -F32 "$EFI_PART"
    mkfs.ext4 -F "$ROOT_PART"
    mount "$ROOT_PART" /mnt
    mkdir -p /mnt/boot/efi
    mount "$EFI_PART" /mnt/boot/efi
  else
    parted -s "$TARGET_DISK" mklabel gpt mkpart primary ext4 1MiB 100%
    ROOT_PART="${TARGET_DISK}1"
    mkfs.ext4 -F "$ROOT_PART"
    mount "$ROOT_PART" /mnt
  fi
}

install_packages() {
  pacstrap /mnt "${PACMAN_BASE[@]}" --noconfirm --needed
  pacstrap /mnt "${PACMAN_CORE[@]}" --noconfirm --needed
  pacstrap /mnt "${PACMAN_NETWORK[@]}" --noconfirm --needed
  pacstrap /mnt "${PACMAN_DESKTOP[@]}" --noconfirm --needed
  pacstrap /mnt "${PACMAN_EXTRA[@]}" --noconfirm --needed
}

generate_fstab_and_locale() {
  genfstab -U /mnt >> /mnt/etc/fstab
  arch-chroot /mnt ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
  arch-chroot /mnt hwclock --systohc
  arch-chroot /mnt sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen || true
  arch-chroot /mnt locale-gen
  echo LANG=en_US.UTF-8 > /mnt/etc/locale.conf
  echo $HOSTNAME > /mnt/etc/hostname
  echo root:$PASSWORD | arch-chroot /mnt chpasswd
}

create_user() {
  arch-chroot /mnt useradd -m -G wheel -s /bin/zsh $USERNAME
  echo $USERNAME:$PASSWORD | arch-chroot /mnt chpasswd
  arch-chroot /mnt sed -i 's/^# %wheel ALL=(ALL) ALL/%wheel ALL=(ALL) ALL/' /etc/sudoers
}

install_bootloader() {
  if [ -d /sys/firmware/efi ]; then
    arch-chroot /mnt pacman -S --noconfirm grub efibootmgr dosfstools os-prober mtools
    arch-chroot /mnt grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB
    arch-chroot /mnt grub-mkconfig -o /boot/grub/grub.cfg
  else
    arch-chroot /mnt pacman -S --noconfirm grub os-prober
    arch-chroot /mnt grub-install --target=i386-pc --recheck "$TARGET_DISK"
    arch-chroot /mnt grub-mkconfig -o /boot/grub/grub.cfg
  fi
}

enable_services() {
  arch-chroot /mnt systemctl enable NetworkManager
  arch-chroot /mnt systemctl enable sshd
  arch-chroot /mnt systemctl enable ufw
  arch-chroot /mnt systemctl enable fail2ban
  arch-chroot /mnt systemctl enable sddm
}

apply_dotfiles() {
  SKEL="/mnt/etc/skel"
  mkdir -p "$SKEL"
  for repo in "${DOTFILE_REPOS[@]}"; do
    TMPD=$(mktemp -d)
    git clone --depth 1 "$repo" "$TMPD" >/dev/null 2>&1 || continue
    cp -r "$TMPD/." "$SKEL/" || true
    rm -rf "$TMPD"
  done
  # Fallback defaults if dotfiles fail
  cat > "$SKEL/.bashrc" <<'BASHRC'
alias ll='ls -lah'
export EDITOR=nano
BASHRC
}

firstboot_tasks() {
  cat > /mnt/root/firstboot.sh <<'FB'
#!/bin/bash
set -e
mkdir -p /root/.tmp
cd /root
git clone --depth 1 https://aur.archlinux.org/yay.git /root/.build-yay || true
cd /root/.build-yay && makepkg -si --noconfirm || true
echo "nameserver 1.1.1.1" > /etc/resolv.conf
ufw --force enable || true
systemctl disable firstboot.service || true
rm -rf /root/.build-yay || true
FB
  chmod +x /mnt/root/firstboot.sh

  cat > /mnt/etc/systemd/system/firstboot.service <<'UNIT'
[Unit]
Description=First boot tasks
After=network.target
[Service]
Type=oneshot
ExecStart=/root/firstboot.sh
[Install]
WantedBy=multi-user.target
UNIT

  arch-chroot /mnt systemctl enable firstboot.service || true
}

# ---------------- MAIN ----------------
require_root
detect_disk
wipe_and_partition
install_packages
generate_fstab_and_locale
create_user
install_bootloader
enable_services
apply_dotfiles
firstboot_tasks

umount -R /mnt || true
reboot


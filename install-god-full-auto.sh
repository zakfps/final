#!/bin/bash
# install-god-full-auto.sh
# Fully automated Arch installer + dotfiles + security + wifi optimizations + optional disk wipe
# WARNING: This script will wipe disks if AUTO_WIPE=1. Read top-of-file notes before running.
set -euo pipefail
IFS=$'\n\t'

# ---------------- CONFIGURATION ----------------
# Set these env vars before running to control behavior:
#   AUTO_WIPE=1      -> perform destructive disk wipe & partitioning automatically (zero-touch).
#   TARGET_DISK=/dev/sdX or /dev/nvme0n1 -> target disk for installation (auto-detect if not set)
#   HOSTNAME=arch-god
#   USERNAME=god
#   PASSWORD=changeme   -> plaintext password used for user & root (change after install)
#   TIMEZONE="America/Chicago"  -> adjust as needed
# Example zero-touch run:
#   export AUTO_WIPE=1 TARGET_DISK=/dev/nvme0n1 USERNAME=zzz PASSWORD=strongpass; curl -L <raw-url> -o s.sh && sudo bash s.sh

# defaults (can be overridden by env)
AUTO_WIPE="${AUTO_WIPE:-0}"
TARGET_DISK="${TARGET_DISK:-}"
HOSTNAME="${HOSTNAME:-arch-god}"
USERNAME="${USERNAME:-god}"
PASSWORD="${PASSWORD:-password}"
TIMEZONE="${TIMEZONE:-America/Chicago}"
ROOT_PART_SIZE_GB="${ROOT_PART_SIZE_GB:-40}"   # root size in GB for non-LVM simple layout (only used for warning)
MIN_ROOT_GB=20   # minimal free GB required on target after partitioning (sanity)

# packages groups (change if needed)
PACMAN_BASE=(base linux linux-firmware linux-headers)
PACMAN_CORE=(sudo vim git wget curl networkmanager iwd wpa_supplicant openssh)
PACMAN_DESKTOP=(plasma kde-applications sddm xorg xorg-xinit)
PACMAN_UTILS=(zsh tmux neofetch fastfetch bash-completion ufw fail2ban gptfdisk)
PACMAN_NETWORK=(wireguard-tools iproute2)
PACMAN_EXTRA=(brave libreoffice-fresh clamav)

# dotfile repos to try (cloned in order). First successful dotfiles will be applied to /etc/skel
DOTFILE_REPOS=(
 "https://github.com/ohmyzsh/ohmyzsh.git"
 "https://github.com/mathiasbynens/dotfiles.git"
 "https://github.com/skwp/dotfiles.git"
)

# AUR helper
AUR_HELPER="yay"

# ---------------- HELPERS ----------------
echoinfo(){ echo -e "\e[1;34m[INFO]\e[0m $*"; }
echowarn(){ echo -e "\e[1;33m[WARN]\e[0m $*"; }
echoerr(){ echo -e "\e[1;31m[ERR]\e[0m $*"; exit 1; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echoerr "This script must be run as root (sudo)."
  fi
}

confirm_auto_wipe_or_exit() {
  if [ "${AUTO_WIPE}" != "1" ]; then
    echowarn "AUTO_WIPE is not set. Script will not perform destructive disk operations."
    echowarn "To perform full automatic install including wipe, re-run with: export AUTO_WIPE=1 TARGET_DISK=/dev/XYZ"
    exit 0
  fi
}

detect_target_disk() {
  if [ -n "$TARGET_DISK" ]; then
    echoinfo "Using TARGET_DISK=${TARGET_DISK}"
    return
  fi
  # choose the largest block device that's not mounted and not the live medium (try heuristics)
  # prefer nvme if present
  candidate=$(lsblk -ndo NAME,TYPE,SIZE,MOUNTPOINT | awk '$2=="disk" && $4=="" {print $1,$3}' | sort -k2 -h | tail -n1 | awk '{print $1}')
  if [ -z "$candidate" ]; then
    echoerr "No unmounted disk found for automatic detection. Set TARGET_DISK manually."
  fi
  if [[ "$candidate" == nvme* ]]; then
    TARGET_DISK="/dev/${candidate}"
  else
    TARGET_DISK="/dev/${candidate}"
  fi
  echoinfo "Auto-detected TARGET_DISK=${TARGET_DISK}"
}

partition_and_format() {
  # Simple layout:
  #   - EFI partition (512M) if system has UEFI
  #   - root partition (rest) formatted ext4
  echoinfo "Wiping and partitioning ${TARGET_DISK}..."
  # wipe partition table
  sgdisk --zap-all "${TARGET_DISK}"
  # create partitions
  if [ -d /sys/firmware/efi ]; then
    # UEFI system
    echoinfo "Detected UEFI. Creating EFI & root"
    parted -s "${TARGET_DISK}" mklabel gpt \
      mkpart primary fat32 1MiB 513MiB \
      set 1 boot on \
      mkpart primary ext4 513MiB 100%
    sleep 1
    # identify partition names
    if [[ "${TARGET_DISK}" == *nvme* ]]; then
      EFI_PART="${TARGET_DISK}p1"
      ROOT_PART="${TARGET_DISK}p2"
    else
      EFI_PART="${TARGET_DISK}1"
      ROOT_PART="${TARGET_DISK}2"
    fi
    echoinfo "Formatting ${EFI_PART} as vfat and ${ROOT_PART} as ext4"
    mkfs.fat -F32 "${EFI_PART}"
    mkfs.ext4 -F "${ROOT_PART}"
  else
    # Legacy BIOS or UEFI in legacy mode: just make single root
    echoinfo "No UEFI detected. Creating single root partition"
    parted -s "${TARGET_DISK}" mklabel gpt mkpart primary ext4 1MiB 100%
    if [[ "${TARGET_DISK}" == *nvme* ]]; then
      ROOT_PART="${TARGET_DISK}p1"
    else
      ROOT_PART="${TARGET_DISK}1"
    fi
    mkfs.ext4 -F "${ROOT_PART}"
    EFI_PART=""
  fi
  # mount
  mount "${ROOT_PART}" /mnt
  mkdir -p /mnt/boot
  if [ -n "${EFI_PART}" ]; then
    mkdir -p /mnt/boot/efi
    mount "${EFI_PART}" /mnt/boot/efi
  fi
  echoinfo "Partitions mounted: root=${ROOT_PART} efi=${EFI_PART}"
}

check_space_after_mount() {
  avail_kb=$(df --output=avail /mnt | tail -1)
  avail_gb=$((avail_kb / 1024 / 1024))
  echoinfo "Available on /mnt: ${avail_gb}GB"
  if [ "$avail_gb" -lt "${MIN_ROOT_GB}" ]; then
    echoerr "After partitioning, available space ${avail_gb}GB < minimum required ${MIN_ROOT_GB}GB. Aborting."
  fi
}

redirect_tmp() {
  mkdir -p /mnt/var/tmp-build
  export TMPDIR="/mnt/var/tmp-build"
  echoinfo "TMPDIR set to ${TMPDIR}"
}

install_stage() {
  local -n arr=$1
  echoinfo "Installing packages: ${arr[*]}"
  pacstrap /mnt "${arr[@]}" --noconfirm --needed
}

generate_fstab() {
  echoinfo "Generating fstab..."
  genfstab -U /mnt >> /mnt/etc/fstab
}

configure_system() {
  # basic locale/time/hostname/root password
  arch-chroot /mnt /bin/bash -lc "ln -sf /usr/share/zoneinfo/${TIMEZONE} /etc/localtime && hwclock --systohc"
  arch-chroot /mnt /bin/bash -lc "sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen || true; locale-gen"
  arch-chroot /mnt /bin/bash -lc "echo LANG=en_US.UTF-8 > /etc/locale.conf"
  arch-chroot /mnt /bin/bash -lc "echo ${HOSTNAME} > /etc/hostname"
  arch-chroot /mnt /bin/bash -lc "echo root:${PASSWORD} | chpasswd"
}

create_user_and_setup() {
  arch-chroot /mnt /bin/bash -lc "useradd -m -G wheel -s /bin/zsh ${USERNAME} || true"
  arch-chroot /mnt /bin/bash -lc "echo ${USERNAME}:${PASSWORD} | chpasswd"
  # allow wheel sudo
  arch-chroot /mnt /bin/bash -lc "sed -i 's/^# %wheel ALL=(ALL) ALL/%wheel ALL=(ALL) ALL/' /etc/sudoers || true"
}

install_bootloader() {
  if [ -d /sys/firmware/efi ]; then
    echoinfo "Installing GRUB for UEFI"
    arch-chroot /mnt /bin/bash -lc "pacman -S --noconfirm grub efibootmgr dosfstools os-prober mtools"
    arch-chroot /mnt /bin/bash -lc "grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB || true"
    arch-chroot /mnt /bin/bash -lc "grub-mkconfig -o /boot/grub/grub.cfg"
  else
    echoinfo "Installing GRUB for BIOS"
    arch-chroot /mnt /bin/bash -lc "pacman -S --noconfirm grub os-prober"
    arch-chroot /mnt /bin/bash -lc "grub-install --target=i386-pc --recheck ${TARGET_DISK}"
    arch-chroot /mnt /bin/bash -lc "grub-mkconfig -o /boot/grub/grub.cfg"
  fi
}

enable_services() {
  arch-chroot /mnt /bin/bash -lc "systemctl enable NetworkManager"
  arch-chroot /mnt /bin/bash -lc "systemctl enable sshd"
  arch-chroot /mnt /bin/bash -lc "systemctl enable ufw || true"
  arch-chroot /mnt /bin/bash -lc "systemctl enable fail2ban || true"
  # SDDM (KDE) if installed
  arch-chroot /mnt /bin/bash -lc "systemctl enable sddm || true"
}

drop_dotfiles_to_skel() {
  echoinfo "Attempting to fetch curated dotfiles to /etc/skel..."
  SKEL="/mnt/etc/skel"
  mkdir -p "${SKEL}"
  DOT_INSTALLED=0
  for repo in "${DOTFILE_REPOS[@]}"; do
    echoinfo "Trying to clone ${repo}..."
    tmpd="$(mktemp -d)"
    if git clone --depth 1 "$repo" "$tmpd" >/dev/null 2>&1; then
      echoinfo "Cloned ${repo}; copying common dotfiles if present."
      for f in .bashrc .zshrc .vimrc .gitconfig .profile .bash_profile; do
        if [ -f "${tmpd}/${f}" ]; then
          cp -v "${tmpd}/${f}" "${SKEL}/" || true
          DOT_INSTALLED=1
        fi
      done
      # oh-my-zsh special-case: copy into /usr/share/oh-my-zsh in target
      if [[ "${repo}" == *"ohmyzsh"* ]]; then
        echoinfo "Copying oh-my-zsh to target /usr/share/oh-my-zsh"
        cp -r "${tmpd}" /mnt/usr/share/oh-my-zsh || true
        cat > "${SKEL}/.zshrc" <<'ZSHRC'
export ZSH="/usr/share/oh-my-zsh"
ZSH_THEME="robbyrussell"
plugins=(git)
source $ZSH/oh-my-zsh.sh
alias ll='ls -lah'
ZSHRC
        DOT_INSTALLED=1
      fi
    else
      echowarn "Could not clone ${repo}. Skipping."
    fi
    rm -rf "${tmpd}"
  done

  if [ "${DOT_INSTALLED}" -eq 0 ]; then
    echoinfo "No external dotfiles applied — writing sane defaults to skel."
    cat > "${SKEL}/.bashrc" <<'BASHRC'
alias ll='ls -lah'
export EDITOR=nano
export PATH=$HOME/bin:$PATH
[ -x "$(command -v neofetch)" ] && neofetch || true
BASHRC
    cat > "${SKEL}/.vimrc" <<'VIMRC'
set number
syntax on
set tabstop=4
set shiftwidth=4
set expandtab
VIMRC
    cat > "${SKEL}/.gitconfig" <<'GITCFG'
[user]
    name = Your Name
    email = you@example.com
[core]
    editor = vim
GITCFG
  fi
}

firstboot_service() {
  echoinfo "Installing first-boot service to run additional tasks as root on first boot."
  cat > /mnt/root/firstboot.sh <<'FB'
#!/bin/bash
set -e
# Example firstboot tasks: install yay, enable wg if present, update system
export TMPDIR=/root/.tmp
mkdir -p "$TMPDIR"
cd /root
# build yay if possible
if command -v git >/dev/null 2>&1; then
  git clone --depth 1 https://aur.archlinux.org/yay.git /root/.build-yay || true
  if [ -d /root/.build-yay ]; then
    (cd /root/.build-yay && makepkg -si --noconfirm) || true
  fi
fi
# set Cloudflare DNS
echo "nameserver 1.1.1.1" > /etc/resolv.conf
# enable ufw
ufw --force enable || true
systemctl disable firstboot.service || true
rm -rf /root/.build-yay || true
FB
  chmod +x /mnt/root/firstboot.sh

  cat > /mnt/etc/systemd/system/firstboot.service <<'UNIT'
[Unit]
Description=First boot tasks (one-shot)
After=network.target

[Service]
Type=oneshot
ExecStart=/root/firstboot.sh

[Install]
WantedBy=multi-user.target
UNIT

  arch-chroot /mnt /bin/bash -lc "systemctl enable firstboot.service || true"
}

aur_helper_build() {
  echoinfo "Building AUR helper (yay) inside target (best effort)"
  arch-chroot /mnt /bin/bash -lc "cd /root && git clone --depth 1 https://aur.archlinux.org/yay.git /root/.build-yay || true && cd /root/.build-yay && makepkg -si --noconfirm || true"
}

# ---------------- MAIN ----------------
require_root

# 1) If user didn't set AUTO_WIPE, run safe info and exit
if [ "${AUTO_WIPE}" != "1" ]; then
  echowarn "AUTO_WIPE != 1 -> running in SAFE MODE (no destructive actions)."
  echoinfo "To run full zero-touch install (including wipe), set these env vars and re-run:"
  echo "  export AUTO_WIPE=1 TARGET_DISK=/dev/nvme0n1 USERNAME=${USERNAME} PASSWORD=strongpass"
  echo "  curl -L <raw-url> -o install-god-full-auto.sh && sudo bash install-god-full-auto.sh"
  exit 0
fi

# 2) If AUTO_WIPE=1, ensure TARGET_DISK is set or auto-detect
if [ -z "${TARGET_DISK}" ]; then
  detect_target_disk
fi

# final confirmation only via AUTO_WIPE variable (no interactive prompt)
echoinfo "Proceeding with destructive install on ${TARGET_DISK} (AUTO_WIPE=1)."
# partition/format/mount
partition_and_format
check_space_after_mount
redirect_tmp

# Install packages in stages (base -> core -> desktop -> utils)
install_stage PACMAN_BASE
install_stage PACMAN_CORE
install_stage PACMAN_UTILS
install_stage PACMAN_NETWORK
install_stage PACMAN_EXTRA
# optional desktop stage
install_stage PACMAN_DESKTOP || true

generate_fstab
configure_system
drop_dotfiles_to_skel
create_user_and_setup
install_bootloader
enable_services
firstboot_service
aur_helper_build

# cleanup
umount -R /mnt || true
echoinfo "Installation complete. Reboot into new system on ${TARGET_DISK}."

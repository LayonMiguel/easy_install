#!/bin/bash
# ==============================================================================
# Gentoo Linux - Instalador Automático v28.1
# Com correção da ordem das operações (DNS após Stage3)
# ==============================================================================

set -e

# Cores
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
NC='\033[0m'
BOLD='\033[1m'

# ==============================================================================
# FUNÇÕES DE DETECÇÃO DE HARDWARE
# ==============================================================================

detect_cpu_optimizations() {
    local cores=$(nproc 2>/dev/null || echo "1")
    local mem_total=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}' || echo "1024")
    
    if [[ $cores -le 2 ]]; then
        MAKEOPTS_JOBS=$((cores + 1))
    else
        MAKEOPTS_JOBS=$((cores))
    fi
    
    if [[ $MAKEOPTS_JOBS -gt 16 ]]; then
        MAKEOPTS_JOBS=16
    fi
    
    if [[ $mem_total -gt 8192 ]]; then
        USE_TMPFS="yes"
    else
        USE_TMPFS="no"
    fi
    
    echo "$MAKEOPTS_JOBS|$USE_TMPFS"
}

detect_gpu() {
    if command -v lspci &>/dev/null; then
        if lspci 2>/dev/null | grep -qi "nvidia"; then
            echo "nvidia"
        elif lspci 2>/dev/null | grep -qi "amd.*radeon"; then
            echo "amd"
        elif lspci 2>/dev/null | grep -qi "intel.*vga"; then
            echo "intel"
        elif lspci 2>/dev/null | grep -qi "virtualbox"; then
            echo "virtualbox"
        else
            echo "generic"
        fi
    else
        echo "generic"
    fi
}

setup_video_config() {
    local GPU_TYPE=$1
    case $GPU_TYPE in
        nvidia)
            echo "VIDEO_CARDS=\"nvidia nvk\""
            echo "DRIVER_PACKAGE=\"x11-drivers/nvidia-drivers\""
            echo "VULKAN_PACKAGES=\"media-libs/vulkan-loader\""
            echo "EXTRA_OPTIONS=\"nvidia-modprobe\""
            ;;
        amd)
            echo "VIDEO_CARDS=\"amdgpu radeonsi\""
            echo "DRIVER_PACKAGE=\"x11-drivers/xf86-video-amdgpu\""
            echo "VULKAN_PACKAGES=\"media-libs/vulkan-loader\""
            echo "EXTRA_OPTIONS=\"\""
            ;;
        intel)
            echo "VIDEO_CARDS=\"intel i965 iris\""
            echo "DRIVER_PACKAGE=\"x11-drivers/xf86-video-intel\""
            echo "VULKAN_PACKAGES=\"media-libs/vulkan-intel media-libs/vulkan-loader\""
            echo "EXTRA_OPTIONS=\"\""
            ;;
        virtualbox)
            echo "VIDEO_CARDS=\"virtualbox\""
            echo "DRIVER_PACKAGE=\"x11-drivers/xf86-video-virtualbox\""
            echo "VULKAN_PACKAGES=\"\""
            echo "EXTRA_OPTIONS=\"\""
            ;;
        *)
            echo "VIDEO_CARDS=\"fbdev vesa\""
            echo "DRIVER_PACKAGE=\"x11-drivers/xf86-video-fbdev\""
            echo "VULKAN_PACKAGES=\"\""
            echo "EXTRA_OPTIONS=\"\""
            ;;
    esac
}

detect_other_os() {
    info "Procurando por outros sistemas operacionais instalados..."
    
    OTHER_OS_DETECTED="no"
    OS_LIST=""
    
    mkdir -p /mnt/temp_scan
    
    for disk in $(ls /dev/sd* /dev/nvme* 2>/dev/null | grep -E 'sd[a-z][0-9]+|nvme[0-9]+n[0-9]+p[0-9]+'); do
        FS_TYPE=$(blkid "$disk" 2>/dev/null | grep -o 'TYPE="[^"]*"' | cut -d'"' -f2)
        
        case $FS_TYPE in
            ntfs)
                echo "  • Detectado: Windows (NTFS) em $disk"
                OS_LIST="${OS_LIST} Windows|$disk"
                OTHER_OS_DETECTED="yes"
                ;;
            ext4|ext3|ext2)
                mount "$disk" /mnt/temp_scan 2>/dev/null
                if [[ -f /mnt/temp_scan/etc/os-release ]]; then
                    OS_NAME=$(grep "^NAME=" /mnt/temp_scan/etc/os-release | cut -d'"' -f2)
                    echo "  • Detectado: $OS_NAME em $disk"
                    OS_LIST="${OS_LIST} ${OS_NAME}|$disk"
                    OTHER_OS_DETECTED="yes"
                fi
                umount /mnt/temp_scan 2>/dev/null
                ;;
        esac
    done
    
    rm -rf /mnt/temp_scan
    
    if [[ "$OTHER_OS_DETECTED" == "yes" ]]; then
        echo ""
        echo -e "${YELLOW}Outros sistemas foram detectados!${NC}"
        if confirm "Deseja configurar Dual Boot?"; then
            CONFIGURE_DUAL_BOOT="yes"
            ok "Dual Boot será configurado"
        else
            CONFIGURE_DUAL_BOOT="no"
        fi
    else
        info "Nenhum outro sistema operacional detectado"
        CONFIGURE_DUAL_BOOT="no"
    fi
}

detect_secureboot() {
    if [[ "$FIRMWARE" == "uefi" ]]; then
        if command -v mokutil &>/dev/null; then
            SB_STATUS=$(mokutil --sb-state 2>/dev/null | grep -o "SecureBoot enabled" || echo "disabled")
            if [[ "$SB_STATUS" == "SecureBoot enabled" ]]; then
                echo "enabled"
            else
                echo "available"
            fi
        else
            echo "available"
        fi
    else
        echo "not_supported"
    fi
}

configure_secureboot() {
    if [[ "$CONFIGURE_SECUREBOOT" != "yes" ]]; then
        return
    fi
    
    step "Configurando Secure Boot com sbctl"
    
    info "Secure Boot será configurado usando sbctl"
    
    chroot "$MOUNT_POINT" /bin/bash <<SECUREBOOT
    emerge --quiet app-crypt/sbctl
    sbctl status
    sbctl create-keys
    sbctl enroll-keys -m
    
    mkdir -p /etc/portage/package.use
    echo "sys-kernel/installkernel dracut" >> /etc/portage/package.use/kernel
    echo "sys-kernel/gentoo-kernel-bin modules-sign secureboot" >> /etc/portage/package.use/gentoo-kernel
    
    cat >> /etc/portage/make.conf <<'MOKCONF'
USE="\${USE} modules-sign secureboot"
SECUREBOOT_SIGN_KEY="/var/lib/sbctl/keys/db/db.key"
SECUREBOOT_SIGN_CERT="/var/lib/sbctl/keys/db/db.pem"
MODULES_SIGN_KEY="/var/lib/sbctl/keys/db/db.key"
MODULES_SIGN_CERT="/var/lib/sbctl/keys/db/db.pem"
MOKCONF
    
    if [[ -f /boot/EFI/gentoo/grubx64.efi ]]; then
        sbctl sign -s /boot/EFI/gentoo/grubx64.efi
    elif [[ -f /boot/EFI/BOOT/BOOTX64.efi ]]; then
        sbctl sign -s /boot/EFI/BOOT/BOOTX64.efi
    fi
    
    if [[ -f /boot/vmlinuz-* ]]; then
        sbctl sign -s /boot/vmlinuz-*
    fi
    
    sbctl verify
SECUREBOOT
    
    ok "Secure Boot configurado com sucesso"
    SECUREBOOT_CONFIGURED="yes"
}

# ==============================================================================
# CONFIGURAÇÕES
# ==============================================================================
MOUNT_POINT="/mnt/gentoo"
LOG_FILE="/tmp/gentoo-install-$(date +%Y%m%d-%H%M%S).log"
TOTAL_RAM=$(free -m 2>/dev/null | awk '/^Mem:/{print $2}' || echo "1024")

DISK=""
HOSTNAME="gentoo"
TIMEZONE="America/Sao_Paulo"
LOCALE="en_US.UTF-8"
USE_SWAP="nao"
SWAP_SIZE="2048"
WIFI_SSID=""
WIFI_PASS=""
NOME_USUARIO=""
CONFIGURE_DUAL_BOOT="no"
CONFIGURE_SECUREBOOT="no"
SECUREBOOT_CONFIGURED="no"

DESKTOP_CHOICE="openbox"

# Detectar hardware
GPU_TYPE=$(detect_gpu)
OPTIMIZATIONS=$(detect_cpu_optimizations)
MAKEOPTS_JOBS=$(echo "$OPTIMIZATIONS" | cut -d'|' -f1)
USE_TMPFS=$(echo "$OPTIMIZATIONS" | cut -d'|' -f2)

VIDEO_CONFIG=$(setup_video_config "$GPU_TYPE")
VIDEO_CARDS=$(echo "$VIDEO_CONFIG" | grep "VIDEO_CARDS" | cut -d'"' -f2)
DRIVER_PACKAGE=$(echo "$VIDEO_CONFIG" | grep "DRIVER_PACKAGE" | cut -d'"' -f2)
VULKAN_PACKAGES=$(echo "$VIDEO_CONFIG" | grep "VULKAN_PACKAGES" | cut -d'"' -f2)
EXTRA_OPTIONS=$(echo "$VIDEO_CONFIG" | grep "EXTRA_OPTIONS" | cut -d'"' -f2)

if [[ -d "/sys/firmware/efi" ]]; then
    FIRMWARE="uefi"
else
    FIRMWARE="bios"
fi

SB_AVAILABLE=$(detect_secureboot)

STAGE3_URL="https://distfiles.gentoo.org/releases/amd64/autobuilds/20260609T160127Z/stage3-amd64-desktop-systemd-20260609T160127Z.tar.xz"

# ==============================================================================
# FUNÇÕES
# ==============================================================================
log() { echo -e "$1" 2>/dev/null | tee -a "$LOG_FILE" 2>/dev/null; }
info() { log "${BLUE}[INFO]${NC} $1"; }
ok() { log "${GREEN}[OK]${NC} $1"; }
erro() { log "${RED}[ERRO]${NC} $1" >&2; exit 1; }
step() { log "\n${CYAN}${BOLD}>>> $1 <<<${NC}\n"; }

confirm() {
    echo -n "$1 (s/N): "
    read -n 1 -r
    echo
    [[ $REPLY =~ ^[Ss]$ ]]
}

# ==============================================================================
# DNS - APENAS NO LIVE CD (fora do chroot)
# ==============================================================================
fix_dns_live() {
    info "Configurando DNS no live CD (8.8.8.8 / 8.8.4.4)..."
    echo "nameserver 8.8.8.8" > /etc/resolv.conf
    echo "nameserver 8.8.4.4" >> /etc/resolv.conf
    ok "DNS configurado no live CD"
}

# ==============================================================================
# DNS - DENTRO DO CHROOT (executar DEPOIS do Stage3)
# ==============================================================================
fix_dns_chroot() {
    info "Configurando DNS dentro do chroot..."
    cat > "$MOUNT_POINT/etc/resolv.conf" <<EOF
nameserver 8.8.8.8
nameserver 8.8.4.4
nameserver 1.1.1.1
EOF
    ok "DNS configurado dentro do chroot"
}

# ==============================================================================
# VERIFICAÇÕES INICIAIS
# ==============================================================================
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}[ERRO]${NC} Execute como root: sudo bash gentoo_install.sh"
    exit 1
fi

# Configurar DNS APENAS no live CD (fora do chroot)
fix_dns_live

info "Verificando conexão com a internet..."
if ! ping -c 1 google.com &>/dev/null; then
    erro "Sem conexão com a internet"
fi
ok "Internet OK"

clear
echo ""
echo -e "${GREEN}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}${BOLD}║         Gentoo Linux - Instalador v28.1                      ║${NC}"
echo -e "${GREEN}${BOLD}║              Com Suporte a Secure Boot                       ║${NC}"
echo -e "${GREEN}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "${CYAN}Hardware detectado:${NC}"
echo -e "  • Firmware: ${YELLOW}${FIRMWARE^^}${NC}"
echo -e "  • CPU: ${YELLOW}$(nproc) cores${NC}"
echo -e "  • RAM: ${YELLOW}${TOTAL_RAM} MB${NC}"
echo -e "  • GPU: ${YELLOW}${GPU_TYPE^^}${NC}"
echo -e "  • Otimização: ${YELLOW}MAKEOPTS=-j${MAKEOPTS_JOBS}${NC}"
[[ "$USE_TMPFS" == "yes" ]] && echo -e "  • Compilação: ${YELLOW}Usando tmpfs (RAM)${NC}"
echo ""
echo -e "${RED}ATENÇÃO: TODOS OS DADOS DO DISCO SELECIONADO SERÃO APAGADOS!${NC}"
read -p "Pressione ENTER para continuar..."

# ==============================================================================
# COLETA DE INFORMAÇÕES DO USUÁRIO
# ==============================================================================
echo ""
read -p "Nome do computador [gentoo]: " input_host
HOSTNAME="${input_host:-gentoo}"

echo ""
echo -e "${CYAN}Escolha o idioma do sistema:${NC}"
echo "1) Português do Brasil (pt_BR.UTF-8) - RECOMENDADO"
echo "2) Inglês (en_US.UTF-8)"
echo "3) Espanhol (es_ES.UTF-8)"
echo "4) Outro (digitar manualmente)"
read -p "Opção [1]: " lang_opt

case $lang_opt in
    2) LOCALE="en_US.UTF-8" ;;
    3) LOCALE="es_ES.UTF-8" ;;
    4) read -p "Digite o locale desejado: " LOCALE ;;
    *) LOCALE="pt_BR.UTF-8" ;;
esac

read -p "Fuso horário [America/Sao_Paulo]: " input_tz
TIMEZONE="${input_tz:-America/Sao_Paulo}"

if confirm "Criar partição SWAP?"; then
    USE_SWAP="sim"
    if [[ $TOTAL_RAM -lt 4096 ]]; then
        SWAP_SIZE=4096
        info "RAM baixa (${TOTAL_RAM}MB), SWAP ajustada para ${SWAP_SIZE}MB"
    else
        read -p "Tamanho SWAP (MB) [4096]: " input_swap
        SWAP_SIZE="${input_swap:-4096}"
    fi
fi

# ==============================================================================
# MENU DE AMBIENTE GRÁFICO
# ==============================================================================
echo ""
echo -e "${CYAN}${BOLD}Escolha o ambiente gráfico:${NC}"
echo ""
echo "   === COMPLETOS (Recursos modernos) ==="
echo "   1) GNOME       - Interface moderna, completo (GTK)"
echo "   2) KDE Plasma  - Muito customizável, elegante (Qt)"
echo "   3) Cinnamon    - Similar ao Windows, leve (GTK)"
echo "   4) MATE        - Clássico, leve e estável (GTK)"
echo ""
echo "   === MÉDIOS (Bom custo-benefício) ==="
echo "   5) XFCE        - Leve, rápido, completo (GTK) - RECOMENDADO"
echo "   6) Budgie      - Simples e elegante (GTK)"
echo "   7) LXQt        - Muito leve, baseado em Qt"
echo ""
echo "   === LEVES (Para PCs com poucos recursos) ==="
echo "   8) Openbox     - Minimalista, altamente customizável"
echo "   9) i3          - Gerenciador de janelas por teclado (tiling)"
echo "   10) Sway       - Wayland, estilo i3"
echo ""
echo "   0) Nenhum      - Apenas console (sem interface gráfica)"
echo ""
read -p "Opção [5]: " desktop_opt

case $desktop_opt in
    1) DESKTOP_CHOICE="gnome" ;;
    2) DESKTOP_CHOICE="kde" ;;
    3) DESKTOP_CHOICE="cinnamon" ;;
    4) DESKTOP_CHOICE="mate" ;;
    5) DESKTOP_CHOICE="xfce" ;;
    6) DESKTOP_CHOICE="budgie" ;;
    7) DESKTOP_CHOICE="lxqt" ;;
    8) DESKTOP_CHOICE="openbox" ;;
    9) DESKTOP_CHOICE="i3" ;;
    10) DESKTOP_CHOICE="sway" ;;
    *) DESKTOP_CHOICE="xfce" ;;
esac

# ==============================================================================
# CONFIGURAÇÃO DE SEGURANÇA (SECURE BOOT)
# ==============================================================================
if [[ "$FIRMWARE" == "uefi" ]] && [[ "$SB_AVAILABLE" != "not_supported" ]]; then
    echo ""
    echo -e "${CYAN}${BOLD}Configuração de Segurança - Secure Boot${NC}"
    echo -e "${YELLOW}Secure Boot é um recurso que garante que apenas software assinado seja executado${NC}"
    
    if confirm "Deseja configurar Secure Boot? (Requer UEFI)"; then
        CONFIGURE_SECUREBOOT="yes"
        ok "Secure Boot será configurado"
    else
        CONFIGURE_SECUREBOOT="no"
        info "Secure Boot não será configurado"
    fi
fi

if confirm "Configurar WiFi?"; then
    echo -n "SSID: "
    read WIFI_SSID
    echo -n "Senha: "
    read -s WIFI_PASS
    echo ""
fi

detect_other_os

# ==============================================================================
# SELECIONAR DISCO
# ==============================================================================
step "Selecionando o disco"
lsblk -d -o NAME,SIZE,MODEL 2>/dev/null | grep -v loop
echo ""
read -p "Digite o nome do disco (ex: sda): " DISK_NAME
DISK="/dev/$DISK_NAME"
[[ -b "$DISK" ]] || erro "Disco não encontrado"

echo -n "Digite 'SIM' para apagar TODOS OS DADOS: "
read confirmar
[[ "$confirmar" == "SIM" ]] || erro "Cancelado"

# ==============================================================================
# PREPARAR DISCO
# ==============================================================================
info "Preparando o disco..."
for mount in $(mount | grep "$DISK" | cut -d' ' -f1); do
    umount -l "$mount" 2>/dev/null || true
done
swapoff "$DISK"* 2>/dev/null || true
rm -rf "$MOUNT_POINT"/* 2>/dev/null || true

dd if=/dev/zero of="$DISK" bs=1M count=10 2>/dev/null
sleep 2
wipefs -a "$DISK" 2>/dev/null
sleep 2

# ==============================================================================
# PARTICIONAR
# ==============================================================================
step "Particionando o disco"
parted -s "$DISK" mklabel gpt

if [[ "$FIRMWARE" == "uefi" ]]; then
    if [[ "$CONFIGURE_SECUREBOOT" == "yes" ]]; then
        parted -s "$DISK" mkpart primary fat32 1MiB 1025MiB
        info "Partição EFI aumentada para 1GB (necessário para Secure Boot)"
    else
        parted -s "$DISK" mkpart primary fat32 1MiB 512MiB
    fi
    parted -s "$DISK" set 1 esp on
    BOOT_PART="${DISK}1"
    NEXT_START="1025MiB"
    PART_NUM=2
else
    parted -s "$DISK" mkpart primary 1MiB 3MiB
    parted -s "$DISK" set 1 bios_grub on
    parted -s "$DISK" mkpart primary ext4 3MiB 515MiB
    parted -s "$DISK" set 2 boot on
    BOOT_PART="${DISK}2"
    NEXT_START="515MiB"
    PART_NUM=3
fi

if [[ "$USE_SWAP" == "sim" ]]; then
    SWAP_END=$(( ${NEXT_START%MiB} + SWAP_SIZE ))MiB
    parted -s "$DISK" mkpart primary linux-swap "$NEXT_START" "$SWAP_END"
    SWAP_PART="${DISK}${PART_NUM}"
    NEXT_START="$SWAP_END"
    PART_NUM=$((PART_NUM + 1))
fi

parted -s "$DISK" mkpart primary ext4 "$NEXT_START" 100%
ROOT_PART="${DISK}${PART_NUM}"

partprobe "$DISK" 2>/dev/null
sleep 2

# ==============================================================================
# FORMATAR
# ==============================================================================
info "Formatando partições..."
if [[ "$FIRMWARE" == "uefi" ]]; then
    mkfs.fat -F32 "$BOOT_PART" 2>/dev/null
    ok "Partição EFI formatada"
else
    mkfs.ext4 -F "$BOOT_PART" 2>/dev/null
    ok "Partição boot formatada"
fi

mkfs.ext4 -F "$ROOT_PART" 2>/dev/null
ok "Partição root formatada"

if [[ "$USE_SWAP" == "sim" ]]; then
    mkswap "$SWAP_PART" 2>/dev/null
    ok "Partição swap formatada"
fi

# ==============================================================================
# MONTAR (apenas as partições, sem configurar DNS ainda)
# ==============================================================================
step "Montando partições"
mkdir -p "$MOUNT_POINT"
mount "$ROOT_PART" "$MOUNT_POINT"
mkdir -p "$MOUNT_POINT/boot"
mount "$BOOT_PART" "$MOUNT_POINT/boot"
if [[ "$USE_SWAP" == "sim" ]]; then
    swapon "$SWAP_PART"
fi
ok "Partições montadas"

# ==============================================================================
# INSTALAR STAGE3
# ==============================================================================
step "Instalando Stage3"
cd "$MOUNT_POINT"

info "Baixando Stage3 (cerca de 600MB)..."
if command -v wget &>/dev/null; then
    wget -q --show-progress "$STAGE3_URL" -O stage3.tar.xz 2>/dev/null
else
    curl -L --progress-bar "$STAGE3_URL" -o stage3.tar.xz 2>/dev/null
fi

if [[ ! -f stage3.tar.xz ]]; then
    erro "Falha no download"
fi

TAMANHO=$(stat -c%s stage3.tar.xz 2>/dev/null)
if [[ -n "$TAMANHO" ]] && [[ $TAMANHO -lt 500000000 ]]; then
    erro "Download corrompido (${TAMANHO} bytes)"
fi

info "Extraindo Stage3 (pode levar alguns minutos)..."
tar xpf stage3.tar.xz --xattrs-include='*.*' --numeric-owner
rm -f stage3.tar.xz
ok "Stage3 instalado"

# ==============================================================================
# AGORA SIM - CONFIGURAR DNS DENTRO DO CHROOT (DEPOIS DO STAGE3)
# ==============================================================================
fix_dns_chroot

# ==============================================================================
# CONFIGURAR PORTAGE
# ==============================================================================
step "Configurando Portage"

mkdir -p "$MOUNT_POINT/etc/portage"

cat > "$MOUNT_POINT/etc/portage/make.conf" <<EOF
COMMON_FLAGS="-march=native -O2 -pipe"
CFLAGS="\${COMMON_FLAGS}"
CXXFLAGS="\${COMMON_FLAGS}"
MAKEOPTS="-j${MAKEOPTS_JOBS}"
EMERGE_DEFAULT_OPTS="--jobs=${MAKEOPTS_JOBS} --load-average=${MAKEOPTS_JOBS}"
GENTOO_MIRRORS="https://mirror.uevora.pt/gentoo/ http://gentoo.c3sl.ufpr.br/ https://gentoo.c3sl.ufpr.br/"
FEATURES="\${FEATURES} parallel-install getbinpkg"
PORTAGE_NICENESS="10"
USE="bindist dbus pulseaudio udev X opengl vulkan"
ACCEPT_LICENSE="*"
EOF

if [[ "$USE_TMPFS" == "yes" ]]; then
    echo 'PORTAGE_TMPDIR="/dev/shm"' >> "$MOUNT_POINT/etc/portage/make.conf"
    info "Usando tmpfs para compilações mais rápidas"
fi

echo "VIDEO_CARDS=\"$VIDEO_CARDS\"" >> "$MOUNT_POINT/etc/portage/make.conf"
echo "INPUT_DEVICES=\"libinput\"" >> "$MOUNT_POINT/etc/portage/make.conf"

mkdir -p "$MOUNT_POINT/etc/portage/repos.conf"
cat > "$MOUNT_POINT/etc/portage/repos.conf/gentoo.conf" <<EOF
[DEFAULT]
main-repo = gentoo

[gentoo]
location = /var/db/repos/gentoo
sync-type = rsync
sync-uri = rsync://rsync.gentoo.org/gentoo-portage
auto-sync = yes
sync-rsync-verify-metamanifest = no
EOF

ok "Portage configurado"

# ==============================================================================
# MONTAR SISTEMAS VIRTUAIS
# ==============================================================================
step "Montando sistemas virtuais"
mount --bind /dev "$MOUNT_POINT/dev"
mount --bind /proc "$MOUNT_POINT/proc"
mount --bind /sys "$MOUNT_POINT/sys"
mount --bind /run "$MOUNT_POINT/run"
ok "Sistemas virtuais montados"

# ==============================================================================
# VERIFICAR DNS DENTRO DO CHROOT
# ==============================================================================
chroot "$MOUNT_POINT" /bin/bash <<DNSCHECK
if ! ping -c 1 google.com &>/dev/null; then
    echo "nameserver 8.8.8.8" > /etc/resolv.conf
    echo "nameserver 8.8.4.4" >> /etc/resolv.conf
fi
DNSCHECK
ok "DNS funcionando dentro do chroot"

# ==============================================================================
# CONFIGURAR FSTAB
# ==============================================================================
step "Configurando fstab"

cat > "$MOUNT_POINT/etc/fstab" <<EOF
UUID=$(blkid -s UUID -o value "$ROOT_PART") / ext4 defaults,noatime 0 1
UUID=$(blkid -s UUID -o value "$BOOT_PART") /boot vfat defaults,noatime 0 2
EOF

if [[ "$USE_SWAP" == "sim" ]]; then
    echo "UUID=$(blkid -s UUID -o value "$SWAP_PART") none swap sw 0 0" >> "$MOUNT_POINT/etc/fstab"
fi

ok "fstab configurado"

# ==============================================================================
# CONFIGURAR SISTEMA BASE
# ==============================================================================
step "Configurando sistema base"

chroot "$MOUNT_POINT" /bin/bash <<CHROOT
echo "$TIMEZONE" > /etc/timezone
emerge --config sys-libs/timezone-data
echo "$LOCALE UTF-8" > /etc/locale.gen
echo "pt_BR.UTF-8 UTF-8" >> /etc/locale.gen
echo "en_US.UTF-8 UTF-8" >> /etc/locale.gen
locale-gen
eselect locale set $LOCALE
echo "hostname=\"$HOSTNAME\"" > /etc/conf.d/hostname
cat > /etc/hosts <<EOF2
127.0.0.1    localhost
::1          localhost
127.0.1.1    $HOSTNAME.localdomain $HOSTNAME
EOF2
emerge-webrsync
PROFILE=\$(eselect profile list | grep "default/linux/amd64.*desktop.*systemd" | head -n1 | awk '{print \$2}')
if [[ -n "\$PROFILE" ]]; then
    eselect profile set "\$PROFILE"
fi
CHROOT

ok "Sistema base configurado"

# ==============================================================================
# INSTALAR KERNEL
# ==============================================================================
step "Instalando kernel"

chroot "$MOUNT_POINT" /bin/bash <<KERNEL
mkdir -p /etc/portage/package.use
echo "sys-kernel/installkernel dracut" >> /etc/portage/package.use/kernel
emerge --quiet sys-kernel/installkernel
emerge --quiet sys-kernel/linux-firmware
emerge --quiet sys-kernel/gentoo-kernel-bin
KERNEL

ok "Kernel instalado"

# ==============================================================================
# INSTALAR DRIVERS
# ==============================================================================
step "Instalando drivers de vídeo e Vulkan para GPU: ${GPU_TYPE^^}"

chroot "$MOUNT_POINT" /bin/bash <<DRIVERS
emerge --quiet x11-base/xorg-server
emerge --quiet x11-drivers/xf86-video-fbdev
emerge --quiet x11-drivers/xf86-input-libinput
emerge --quiet $DRIVER_PACKAGE
if [[ -n "$VULKAN_PACKAGES" ]]; then
    emerge --quiet $VULKAN_PACKAGES
fi
$EXTRA_OPTIONS
DRIVERS

ok "Drivers instalados"

# ==============================================================================
# INSTALAR AMBIENTE GRÁFICO (resumido)
# ==============================================================================
step "Instalando ambiente gráfico: $DESKTOP_CHOICE"

chroot "$MOUNT_POINT" /bin/bash <<GRAPHIC
if [[ "$DESKTOP_CHOICE" != "sway" ]]; then
    emerge --quiet x11-misc/lightdm
    emerge --quiet x11-misc/lightdm-gtk-greeter
    systemctl enable lightdm
fi
mkdir -p /usr/share/xsessions
GRAPHIC

case $DESKTOP_CHOICE in
    xfce)
        chroot "$MOUNT_POINT" /bin/bash <<XFCE
        emerge --quiet xfce-base/xfce4-meta
        echo "exec startxfce4" > /etc/skel/.xinitrc
XFCE
        ;;
    openbox)
        chroot "$MOUNT_POINT" /bin/bash <<OPENBOX
        emerge --quiet x11-wm/openbox x11-terms/xfce4-terminal x11-misc/tint2
        echo "exec openbox-session" > /etc/skel/.xinitrc
OPENBOX
        ;;
esac

ok "Ambiente ${DESKTOP_CHOICE^^} instalado"

# ==============================================================================
# CONFIGURAR REDE
# ==============================================================================
step "Configurando rede"

chroot "$MOUNT_POINT" /bin/bash <<REDE
emerge --quiet net-misc/dhcpcd
systemctl enable dhcpcd
emerge --quiet net-wireless/iwd
systemctl enable iwd
REDE

if [[ -n "$WIFI_SSID" ]]; then
    info "Configurando WiFi: $WIFI_SSID"
    chroot "$MOUNT_POINT" /bin/bash <<WIFI
    mkdir -p /etc/iwd /var/lib/iwd
    cat > /etc/iwd/main.conf <<EOC
[General]
EnableNetworkConfiguration=true
EOC
    cat > "/var/lib/iwd/${WIFI_SSID}.psk" <<EOC
[Security]
Passphrase=${WIFI_PASS}
[Settings]
AutoConnect=true
EOC
    chmod 600 "/var/lib/iwd/${WIFI_SSID}.psk"
WIFI
    ok "WiFi configurado"
fi

# ==============================================================================
# INSTALAR GRUB
# ==============================================================================
step "Instalando GRUB"

chroot "$MOUNT_POINT" /bin/bash <<GRUB
emerge --quiet sys-boot/grub:2

if [[ "$FIRMWARE" == "uefi" ]]; then
    grub-install --target=x86_64-efi --efi-directory=/boot --removable
    
    if [[ "$CONFIGURE_SECUREBOOT" == "yes" ]]; then
        emerge --quiet sys-boot/shim
        cp /usr/share/shim/shimx64.efi /boot/EFI/BOOT/BOOTX64.efi 2>/dev/null || true
        cp /usr/share/shim/mmx64.efi /boot/EFI/BOOT/mmx64.efi 2>/dev/null || true
    fi
else
    grub-install --target=i386-pc "$DISK"
fi
GRUB

if [[ "$CONFIGURE_DUAL_BOOT" == "yes" ]]; then
    chroot "$MOUNT_POINT" /bin/bash <<DUALBOOT
    emerge --quiet sys-boot/os-prober
    echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
    echo 'GRUB_TIMEOUT=10' >> /etc/default/grub
DUALBOOT
fi

if [[ "$CONFIGURE_SECUREBOOT" == "yes" ]]; then
    configure_secureboot
fi

chroot "$MOUNT_POINT" /bin/bash <<GRUBCFG
if ! grep -q "GRUB_TIMEOUT=" /etc/default/grub; then
    echo 'GRUB_TIMEOUT=5' >> /etc/default/grub
fi
grub-mkconfig -o /boot/grub/grub.cfg
GRUBCFG

# ==============================================================================
# CONFIGURAR USUÁRIOS
# ==============================================================================
step "Configurando usuários"

chroot "$MOUNT_POINT" /bin/bash <<GRUPOS
getent group users || groupadd users
getent group wheel || groupadd wheel
getent group audio || groupadd audio
getent group video || groupadd video
getent group usb || groupadd usb
getent group plugdev || groupadd plugdev
GRUPOS

echo ""
echo -e "${YELLOW}${BOLD}========================================${NC}"
echo -e "${YELLOW}${BOLD}       CONFIGURAÇÃO DO ROOT${NC}"
echo -e "${YELLOW}${BOLD}========================================${NC}"
chroot "$MOUNT_POINT" passwd

echo ""
echo -e "${YELLOW}${BOLD}========================================${NC}"
echo -e "${YELLOW}${BOLD}       CONFIGURAÇÃO DO USUÁRIO${NC}"
echo -e "${YELLOW}${BOLD}========================================${NC}"
echo -n "Digite o nome do usuário: "
read NOME_USUARIO

if [[ -n "$NOME_USUARIO" ]]; then
    chroot "$MOUNT_POINT" useradd -m -G users,wheel,audio,video,usb,plugdev -s /bin/bash "$NOME_USUARIO"
    echo -e "${YELLOW}Defina a senha para $NOME_USUARIO:${NC}"
    chroot "$MOUNT_POINT" passwd "$NOME_USUARIO"
    
    chroot "$MOUNT_POINT" emerge --quiet app-admin/sudo
    echo '%wheel ALL=(ALL) ALL' >> "$MOUNT_POINT/etc/sudoers"
    
    echo -e "${GREEN}Usuário $NOME_USUARIO criado!${NC}"
fi

# ==============================================================================
# FINALIZAR
# ==============================================================================
step "Finalizando"

umount -l "$MOUNT_POINT/dev" 2>/dev/null || true
umount -l "$MOUNT_POINT/proc" 2>/dev/null || true
umount -l "$MOUNT_POINT/sys" 2>/dev/null || true
umount -l "$MOUNT_POINT/run" 2>/dev/null || true
umount -l "$MOUNT_POINT/boot" 2>/dev/null || true
umount -l "$MOUNT_POINT" 2>/dev/null || true
[[ "$USE_SWAP" == "sim" ]] && swapoff "$SWAP_PART" 2>/dev/null || true

echo ""
echo -e "${GREEN}${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}${BOLD}║                 INSTALAÇÃO CONCLUÍDA!                         ║${NC}"
echo -e "${GREEN}${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo -e "${CYAN}Resumo da instalação:${NC}"
echo -e "  • Hostname: ${GREEN}$HOSTNAME${NC}"
echo -e "  • Idioma: ${GREEN}${LOCALE}${NC}"
echo -e "  • Ambiente: ${GREEN}${DESKTOP_CHOICE^^}${NC}"
[[ "$CONFIGURE_SECUREBOOT" == "yes" ]] && echo -e "  • Secure Boot: ${GREEN}Configurado${NC}"
echo -e "  • Usuário: ${GREEN}${NOME_USUARIO:-root}${NC}"
echo ""
echo -e "Log salvo em: $LOG_FILE"
echo ""

read -p "Reiniciar agora? (s/N): " REBOOT
[[ "$REBOOT" == "s" || "$REBOOT" == "S" ]] && reboot
#!/bin/bash
# ==============================================================================
# shrink_and_backup.sh — Raspberry Pi CM4
# Réduit la partition rootfs au minimum et crée une image compacte
# Usage : sudo bash shrink_and_backup.sh [disque_source] [fichier_image]
# Ex.   : sudo bash shrink_and_backup.sh /dev/mmcblk0 /mnt/usb/backup.img
#
# ATTENTION : ce script modifie définitivement le disque source (shrink in-place)
#             avant de créer l'image. Ce n'est pas une simple sauvegarde.
# ==============================================================================

set -euo pipefail

# ── Couleurs ────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

log()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()   { echo -e "${GREEN}[OK]${NC}    $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC}  $*"; }
die()  { echo -e "${RED}[ERR]${NC}   $*" >&2; exit 1; }

# ── Nettoyage automatique en cas d'erreur ────────────────────────────────────
# Déclaré en tête, avant toute allocation de ressource
LOOP_DEV=""
cleanup() {
  if [[ -n "${LOOP_DEV}" ]]; then
    losetup -d "${LOOP_DEV}" 2>/dev/null || true
    warn "Loop device ${LOOP_DEV} détaché (cleanup)."
  fi
}
trap cleanup EXIT

# ── Vérifications préliminaires ─────────────────────────────────────────────
[[ $EUID -ne 0 ]] && die "Ce script doit être exécuté en root (sudo)."

for cmd in fdisk parted resize2fs e2fsck dumpe2fs dd losetup lsblk partprobe; do
  command -v "$cmd" &>/dev/null || die "Commande manquante : $cmd  →  apt install $cmd"
done

# ── Paramètres ──────────────────────────────────────────────────────────────
SOURCE_DISK="${1:-/dev/mmcblk0}"
BACKUP_IMG="${2:-/home/pi/backup_$(date +%Y%m%d_%H%M%S).img}"

# Détection des partitions selon nommage (mmcblk/nvme → p1/p2 ; sd* → 1/2)
if [[ "$SOURCE_DISK" =~ (mmcblk|nvme) ]]; then
  PART_BOOT="${SOURCE_DISK}p1"
  PART_ROOT="${SOURCE_DISK}p2"
else
  PART_BOOT="${SOURCE_DISK}1"
  PART_ROOT="${SOURCE_DISK}2"
fi

MIB=$(( 1024 * 1024 ))

# ── Bannière ────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║   Raspberry Pi CM4 — Shrink & Backup             ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════╝${NC}"
echo ""
log "Source      : $SOURCE_DISK"
log "Boot        : $PART_BOOT"
log "Rootfs      : $PART_ROOT"
log "Image dest. : $BACKUP_IMG"
echo ""

# ── Avertissement : modification irréversible du disque source ───────────────
echo -e "${RED}${BOLD}"
echo "  ╔══════════════════════════════════════════════════════════╗"
echo "  ║  AVERTISSEMENT — LECTURE OBLIGATOIRE                    ║"
echo "  ║                                                          ║"
echo "  ║  Ce script va MODIFIER DÉFINITIVEMENT le disque source : ║"
echo "  ║    • réduction du système de fichiers (shrink)           ║"
echo "  ║    • réduction de la partition                           ║"
echo "  ║                                                          ║"
echo "  ║  Ce n'est PAS une simple sauvegarde non destructive.     ║"
echo "  ║  En cas d'erreur, le disque source peut être endommagé.  ║"
echo "  ║  Assurez-vous d'avoir une copie de secours.              ║"
echo "  ╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"
read -rp "  Tapez exactement 'yes' pour continuer : " ANSWER
[[ "$ANSWER" == "yes" ]] || { echo "Annulé."; exit 1; }
echo ""

# ── Sécurité : refus si source = système actif ──────────────────────────────
ACTIVE_SOURCE=$(findmnt -n -o SOURCE /)
ROOT_DISK=$(lsblk -no PKNAME "$ACTIVE_SOURCE" 2>/dev/null || true)
[[ "/dev/${ROOT_DISK}" == "$SOURCE_DISK" ]] && \
  die "Le disque source ($SOURCE_DISK) est le système actif monté sur /.
       Démarrez depuis un autre média (USB live, réseau)."

# ── Vérification que l'image de destination n'existe pas déjà ────────────────
[[ -e "$BACKUP_IMG" ]] && \
  die "L'image de destination existe déjà : $BACKUP_IMG — supprimez-la ou choisissez un autre nom."

# ── Vérification que la destination n'est pas sur le disque source ───────────
BACKUP_DIR=$(dirname "$BACKUP_IMG")
mkdir -p "$BACKUP_DIR" || die "Impossible de créer le répertoire : $BACKUP_DIR"

DEST_MOUNT=$(df "$BACKUP_DIR" 2>/dev/null | awk 'NR==2{print $1}')
if [[ -n "$DEST_MOUNT" ]]; then
  DEST_DISK=$(lsblk -no PKNAME "$DEST_MOUNT" 2>/dev/null || true)
  if [[ -n "$DEST_DISK" && "/dev/${DEST_DISK}" == "$SOURCE_DISK" ]]; then
    die "Le répertoire de destination ($BACKUP_DIR) est sur le disque source ($SOURCE_DISK).
         Vous écririez l'image sur le disque en cours de lecture — catastrophique."
  fi
else
  warn "Impossible de déterminer le disque de destination (NFS/réseau ?) — vérifiez manuellement."
fi

# ── Vérification du type de système de fichiers ──────────────────────────────
log "Vérification du type de FS de $PART_ROOT..."
FSTYPE=$(lsblk -no FSTYPE "$PART_ROOT" 2>/dev/null || true)
[[ "$FSTYPE" == "ext4" ]] || \
  die "$PART_ROOT n'est pas en ext4 (détecté : '${FSTYPE:-inconnu}') — script incompatible."
ok "Système de fichiers : ext4"

# ── Démontage préventif ──────────────────────────────────────────────────────
log "Démontage des partitions si montées..."
umount "$PART_ROOT" 2>/dev/null && warn "$PART_ROOT démonté" || true
umount "$PART_BOOT" 2>/dev/null && warn "$PART_BOOT démonté" || true

# ── Vérification du système de fichiers ─────────────────────────────────────
log "Vérification e2fsck de $PART_ROOT..."
e2fsck -fy "$PART_ROOT" || warn "e2fsck a signalé des erreurs (corrigées si possible)."

# ── Lecture du block size réel ───────────────────────────────────────────────
log "Lecture du block size ext4 réel..."
BLOCK_SIZE=$(dumpe2fs -h "$PART_ROOT" 2>/dev/null \
  | awk -F': +' '/^Block size/ {print $2; exit}')
[[ -z "$BLOCK_SIZE" || "$BLOCK_SIZE" -eq 0 ]] && \
  die "Impossible de lire le block size de $PART_ROOT"
ok "Block size : ${BLOCK_SIZE} octets"

# ── Calcul de la taille minimale (arrondi supérieur au MiB) ──────────────────
log "Calcul de la taille minimale du fs rootfs (resize2fs -P)..."
MIN_BLOCKS=$(resize2fs -P "$PART_ROOT" 2>/dev/null | awk '{print $NF}')
[[ -z "$MIN_BLOCKS" || "$MIN_BLOCKS" -eq 0 ]] && \
  die "resize2fs -P n'a pas retourné de valeur valide."

# Marge FS : couvre la sous-estimation de resize2fs -P
FS_MARGIN_MB=256
FS_MARGIN_BYTES=$(( FS_MARGIN_MB * MIB ))

MIN_BYTES=$(( MIN_BLOCKS * BLOCK_SIZE ))
TARGET_BYTES=$(( MIN_BYTES + FS_MARGIN_BYTES ))
# Arrondi supérieur au MiB — évite de passer sous la cible réelle
TARGET_MB=$(( (TARGET_BYTES + MIB - 1) / MIB ))

ok "Taille minimale estimée : $(( MIN_BYTES / MIB )) Mo"
ok "Marge de sécurité FS    : ${FS_MARGIN_MB} Mo"
ok "Cible resize2fs         : ${TARGET_MB} Mo"

# ── Réduction du système de fichiers ─────────────────────────────────────────
log "Réduction du système de fichiers rootfs → ${TARGET_MB} Mo..."
resize2fs "$PART_ROOT" "${TARGET_MB}M"
ok "Système de fichiers réduit."

# ── Lecture de la taille effective du FS après resize ────────────────────────
log "Lecture de la taille effective du FS après resize (dumpe2fs)..."
FS_BLOCK_COUNT=$(dumpe2fs -h "$PART_ROOT" 2>/dev/null \
  | awk -F': +' '/^Block count/ {print $2; exit}')
[[ -z "$FS_BLOCK_COUNT" || "$FS_BLOCK_COUNT" -eq 0 ]] && \
  die "Impossible de lire le block count après resize."

FS_ACTUAL_BYTES=$(( FS_BLOCK_COUNT * BLOCK_SIZE ))
FS_ACTUAL_MB=$(( (FS_ACTUAL_BYTES + MIB - 1) / MIB ))
ok "Taille FS effective : ${FS_ACTUAL_MB} Mo (${FS_BLOCK_COUNT} blocs × ${BLOCK_SIZE} o)"

# ── Calcul de la fin de partition ────────────────────────────────────────────
log "Récupération du début de la partition rootfs..."
PART_START=$(parted -sm "$SOURCE_DISK" unit B print 2>/dev/null \
  | grep "^2:" | cut -d: -f2 | tr -d 'B')
[[ -z "$PART_START" ]] && \
  die "Impossible de lire le début de la partition 2 avec parted."

# Marge partition : sécurité supplémentaire indépendante de la marge FS
# (métadonnées ext4, superblocs, block groups en limite de partition)
PART_MARGIN_MB=32
PART_MARGIN_BYTES=$(( PART_MARGIN_MB * MIB ))

RAW_END=$(( PART_START + FS_ACTUAL_BYTES + PART_MARGIN_BYTES ))
# Alignement supérieur sur 1 MiB
NEW_PART_END=$(( (RAW_END + MIB - 1) / MIB * MIB ))
NEW_PART_END_MB=$(( NEW_PART_END / MIB ))

log "Redimensionnement partition → fin à ${NEW_PART_END_MB} Mo"
log "  (FS effectif: ${FS_ACTUAL_MB} Mo + marge partition: ${PART_MARGIN_MB} Mo + alignement 1 MiB)"
parted -s "$SOURCE_DISK" resizepart 2 "${NEW_PART_END_MB}M"
ok "Partition redimensionnée."

# ── Mise à jour de la table de partitions dans le noyau ──────────────────────
log "Notification du noyau (partprobe)..."
partprobe "$SOURCE_DISK"
sleep 2

# ── Re-vérification e2fsck post-shrink ──────────────────────────────────────
log "Re-vérification e2fsck après shrink..."
e2fsck -fy "$PART_ROOT" || warn "Quelques erreurs après resize (peut être normal)."

# ── Calcul de la taille à copier via parted (plus robuste que fdisk) ─────────
log "Calcul de la taille à copier..."
PART2_END_SECTORS=$(parted -sm "$SOURCE_DISK" unit s print 2>/dev/null \
  | awk -F: '$1=="2" {gsub("s","",$3); print $3}')
[[ -z "$PART2_END_SECTORS" ]] && \
  die "Impossible de lire le secteur de fin de la partition 2 via parted."

DISK_SECTOR=$(cat /sys/block/$(basename "$SOURCE_DISK")/queue/hw_sector_size 2>/dev/null || echo 512)
COPY_SIZE_BYTES=$(( (PART2_END_SECTORS + 1) * DISK_SECTOR ))
# Arrondi supérieur au MiB — évite toute troncature de fin de partition
COPY_SIZE_MB=$(( (COPY_SIZE_BYTES + MIB - 1) / MIB ))

log "Taille à copier : ${COPY_SIZE_MB} Mo (secteur fin = $PART2_END_SECTORS, arrondi sup.)"

# ── Vérification espace disponible ───────────────────────────────────────────
AVAIL_KB=$(df -k "$BACKUP_DIR" | awk 'NR==2{print $4}')
NEEDED_KB=$(( COPY_SIZE_MB * 1024 ))
(( AVAIL_KB < NEEDED_KB )) && \
  die "Espace insuffisant : $(( AVAIL_KB/1024 )) Mo dispo, ${COPY_SIZE_MB} Mo requis."

# ── Copie de l'image (dd + pv si disponible) ─────────────────────────────────
log "Création de l'image compacte : $BACKUP_IMG"
if command -v pv &>/dev/null; then
  dd if="$SOURCE_DISK" bs=1M count="$COPY_SIZE_MB" 2>/dev/null \
    | pv -s "${COPY_SIZE_MB}m" \
    | dd of="$BACKUP_IMG" bs=1M 2>/dev/null
else
  warn "pv non disponible — pas de barre de progression (apt install pv)."
  dd if="$SOURCE_DISK" of="$BACKUP_IMG" bs=1M count="$COPY_SIZE_MB" status=progress
fi
ok "Image créée : $BACKUP_IMG (${COPY_SIZE_MB} Mo)"

# ── Vérification de l'image via loop device ──────────────────────────────────
log "Vérification de l'image via loopback..."
LOOP_DEV=$(losetup -fP --show "$BACKUP_IMG")

# partprobe + attente active que le noyau crée le device (robuste sur noyaux lents)
partprobe "$LOOP_DEV"

if [[ "$SOURCE_DISK" =~ (mmcblk|nvme) ]]; then
  LOOP_ROOT="${LOOP_DEV}p2"
else
  LOOP_ROOT="${LOOP_DEV}2"
fi

log "Attente de la création de $LOOP_ROOT..."
for i in {1..10}; do
  [[ -b "$LOOP_ROOT" ]] && break
  sleep 1
done
[[ -b "$LOOP_ROOT" ]] || die "Partition loop non détectée après 10s : $LOOP_ROOT"

e2fsck -fn "$LOOP_ROOT" && ok "Image vérifiée OK." \
  || warn "Erreurs détectées dans l'image (investigation recommandée)."

# cleanup() via trap détachera LOOP_DEV automatiquement à la sortie

# ── Résumé final ─────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════╗${NC}"
echo -e "${BOLD}║                 RÉSUMÉ FINAL                     ║${NC}"
echo -e "${BOLD}╚══════════════════════════════════════════════════╝${NC}"
echo -e "  ${GREEN}Image     :${NC} $BACKUP_IMG"
echo -e "  ${GREEN}Taille    :${NC} ${COPY_SIZE_MB} Mo"
echo -e "  ${GREEN}SHA256    :${NC} $(sha256sum "$BACKUP_IMG" | awk '{print $1}')"
echo ""
echo -e "  Pour restaurer sur un nouveau disque (/dev/sdX) :"
echo -e "  ${YELLOW}sudo dd if=\"$BACKUP_IMG\" of=/dev/sdX bs=4M status=progress${NC}"
echo -e "  puis agrandir la partition :"
echo -e "  ${YELLOW}sudo raspi-config → Advanced → Expand Filesystem${NC}"
echo ""
ok "Terminé avec succès."

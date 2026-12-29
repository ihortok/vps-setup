#!/bin/bash
################################################################################
# Swap File Setup Script
################################################################################
#
# Adds a swap file, so a server with little RAM survives short memory peaks. Ubuntu's cloud images come
# without swap. The Docker flow needs it on a 2 GB server: images are built there while the apps run.
#
# Usage:
#   bash setup_swap.sh          # 2 GB
#   bash setup_swap.sh 4        # 4 GB
#
# Works on hosts set up by ruby_vps.sh or docker_vps.sh, before or after them. It does nothing if the
# server already has swap. To resize or remove swap, see "Swap" in OPERATIONS.md.
#
# This script is idempotent and safe to re-run.
#
################################################################################

set -euo pipefail

################################################################################
# Configuration Variables
################################################################################

SWAP_FILE="/swapfile"
SIZE_GB="${1:-2}"
# Disk space that must stay free after the swap file is created
MIN_FREE_GB=3

################################################################################
# Color codes for output
################################################################################

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

################################################################################
# Helper Functions
################################################################################

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

################################################################################
# Checks
################################################################################

if [[ ! "$SIZE_GB" =~ ^[1-9][0-9]?$ ]]; then
    log_error "Size must be a whole number of GB from 1 to 99, for example: bash setup_swap.sh 2"
    exit 1
fi

if [ -n "$(swapon --show --noheadings)" ]; then
    log_info "Swap is already on, nothing to do:"
    swapon --show
    exit 0
fi

################################################################################
# Create the swap file
################################################################################

if sudo test -e "$SWAP_FILE"; then
    # Only a finished swap file gets this name (see below), so this one was just turned off
    if [ "$(sudo blkid -p -s TYPE -o value "$SWAP_FILE")" != "swap" ]; then
        log_error "$SWAP_FILE exists but is not a swap file. Check it and move it away, then re-run."
        exit 1
    fi
    log_info "Using the existing swap file: $SWAP_FILE"
else
    FREE_GB=$(( $(df --output=avail -k / | tail -1) / 1024 / 1024 ))
    if (( FREE_GB < SIZE_GB + MIN_FREE_GB )); then
        log_error "Not enough disk space: ${FREE_GB} GB free, but ${SIZE_GB} GB of swap must leave ${MIN_FREE_GB} GB free."
        exit 1
    fi

    log_info "Creating a ${SIZE_GB} GB swap file..."
    # Under a temporary name until it is ready, so an interrupted run leaves nothing half-done behind.
    # Mode 600: swap can hold passwords and keys from memory.
    sudo rm -f "$SWAP_FILE.tmp"
    sudo install -m 600 /dev/null "$SWAP_FILE.tmp"
    sudo fallocate -l "${SIZE_GB}G" "$SWAP_FILE.tmp"
    sudo mkswap "$SWAP_FILE.tmp" >/dev/null
    sudo mv "$SWAP_FILE.tmp" "$SWAP_FILE"
fi

################################################################################
# Turn it on, now and at every boot
################################################################################

if ! sudo swapon "$SWAP_FILE"; then
    log_error "Could not turn on $SWAP_FILE. Some container-based VPS plans don't allow swap files."
    exit 1
fi

if ! grep -qE "^${SWAP_FILE}[[:space:]]" /etc/fstab; then
    echo "$SWAP_FILE none swap sw 0 0" | sudo tee -a /etc/fstab >/dev/null
fi

log_success "Swap is on and will come back after a reboot:"
swapon --show

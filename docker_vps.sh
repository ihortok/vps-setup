#!/bin/bash

################################################################################
# Ubuntu 24.04 VPS Setup Script for the Docker (Compose) Flow
################################################################################
#
# Prepares a host to run the Aronnax ecosystem as a Docker Compose stack (the stack itself lives in
# aronnax-dev: docker-compose*.yaml + docs/DOCKER.md). Compared to ruby_vps.sh, the host needs no
# rbenv/Ruby, Node, PostgreSQL, Redis, Nginx or Passenger: everything runs in containers. This script
# installs Docker and applies the same host hardening as ruby_vps.sh.
#
# Safe on a host already provisioned by ruby_vps.sh (for a side-by-side migration): the hardening
# blocks use the same files and guards, so they are skipped there, and this script never touches
# Nginx, Passenger, PostgreSQL, Redis or the Sidekiq units.
#
# IMPORTANT: DO NOT RUN THIS SCRIPT AS ROOT!
#
# If you are setting up a fresh VPS, follow these steps BEFORE running this script:
#
# 1. SSH into your VPS as root:
#    ssh root@your-vps-ip
#
# 2. Change the root password:
#    passwd
#
# 3. Create a deploy user:
#    adduser deploy
#
# 4. Add deploy to the sudo group:
#    usermod -aG sudo deploy
#
# 5. Configure SSH authorized keys for the deploy user:
#    mkdir -p /home/deploy/.ssh
#    cp /root/.ssh/authorized_keys /home/deploy/.ssh/authorized_keys
#    chown -R deploy:deploy /home/deploy/.ssh
#    chmod 700 /home/deploy/.ssh
#    chmod 600 /home/deploy/.ssh/authorized_keys
#
# 6. (Optional) Test SSH login as deploy user from another terminal before logging out as root
#
# 7. Exit root session and log in as deploy user:
#    exit
#    ssh deploy@your-vps-ip
#
# 8. Install git and clone this repository (sudo required for git install):
#    sudo apt-get update -qq && sudo apt-get install -y -qq --no-install-recommends git
#    git clone https://github.com/ihortok/vps-setup.git ~/vps-setup
#
# 9. Run this script as the deploy user:
#    bash ~/vps-setup/docker_vps.sh
#
# 10. Log out and back in (docker group membership), then follow "First-time setup" in
#     aronnax-dev/docs/DOCKER.md to clone the stack into ~/aronnax and deploy.
#
# This script is idempotent and safe to re-run.
#
################################################################################

# Exit on any error, undefined variables, and pipe failures
set -euo pipefail

################################################################################
# Configuration Variables
################################################################################

DEPLOY_USER="deploy"
# Where the compose stack and the app checkouts live (aronnax-dev/docs/DOCKER.md "Server layout")
STACK_DIR="/home/$DEPLOY_USER/aronnax"

################################################################################
# Color codes for output
################################################################################

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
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

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

################################################################################
# Verify User
################################################################################

log_info "Verifying user permissions..."

CURRENT_USER=$(whoami)
if [ "$CURRENT_USER" != "$DEPLOY_USER" ]; then
    log_error "This script must be run as the '$DEPLOY_USER' user, not '$CURRENT_USER'."
    log_error "Please read the comments at the top of this script for setup instructions."
    exit 1
fi

# Verify sudo access
if ! sudo -n true 2>/dev/null; then
    log_warning "This script requires sudo access. You may be prompted for your password."
fi

log_success "Running as $DEPLOY_USER user with sudo access"

################################################################################
# System Update
################################################################################

log_info "Updating system package lists..."
sudo apt-get update -qq

log_info "Upgrading installed packages..."
sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq

log_success "System packages updated"

################################################################################
# Install Base Utilities
################################################################################

log_info "Installing base utilities..."

PACKAGES=(
    # Version control (the server builds images from git checkouts)
    git

    # Utilities (curl + gnupg + ca-certificates are needed for Docker's apt repository)
    curl
    gnupg
    ca-certificates
)

sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${PACKAGES[@]}"

log_success "Base utilities installed"

################################################################################
# Install Docker Engine + Compose plugin (official Docker apt repository)
################################################################################

log_info "Installing Docker Engine..."

DOCKER_KEYRING="/etc/apt/keyrings/docker.asc"
DOCKER_SOURCES="/etc/apt/sources.list.d/docker.list"

if command_exists docker; then
    log_info "Docker already installed: $(docker --version)"
else
    # Ubuntu's own docker.io / containerd packages conflict with Docker's packages
    for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
        if dpkg -s "$pkg" >/dev/null 2>&1; then
            log_error "Conflicting package '$pkg' is installed. Remove it first: sudo apt-get remove $pkg"
            exit 1
        fi
    done

    if [ ! -f "$DOCKER_KEYRING" ]; then
        sudo install -m 0755 -d /etc/apt/keyrings
        sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "$DOCKER_KEYRING"
        sudo chmod a+r "$DOCKER_KEYRING"
    fi

    if [ ! -f "$DOCKER_SOURCES" ]; then
        # shellcheck disable=SC1091 # /etc/os-release exists on every Ubuntu host
        CODENAME="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
        echo "deb [arch=$(dpkg --print-architecture) signed-by=$DOCKER_KEYRING] https://download.docker.com/linux/ubuntu $CODENAME stable" \
            | sudo tee "$DOCKER_SOURCES" > /dev/null
    fi

    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

    log_success "Docker installed: $(docker --version)"
fi

sudo systemctl enable --now docker >/dev/null 2>&1
log_info "Compose: $(sudo docker compose version)"

################################################################################
# Configure the Docker daemon
################################################################################

log_info "Configuring the Docker daemon..."

DOCKER_DAEMON_JSON="/etc/docker/daemon.json"

# Default log rotation for every container (the compose stack also sets it per service), and
# live-restore so containers keep running while dockerd restarts (e.g. unattended upgrades).
# Written only when absent: edit the file directly to adjust; it is NOT overwritten on re-runs.
if [ -f "$DOCKER_DAEMON_JSON" ]; then
    log_info "Docker daemon config already exists, skipping write: $DOCKER_DAEMON_JSON"
else
    sudo tee "$DOCKER_DAEMON_JSON" > /dev/null <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "5" },
  "live-restore": true
}
EOF

    # Restarting dockerd stops running containers until live-restore is in effect, so only restart
    # when nothing is running yet.
    if [ -z "$(sudo docker ps -q)" ]; then
        sudo systemctl restart docker
        log_success "Docker daemon configured (log rotation, live-restore)"
    else
        log_warning "Containers are running: restart Docker later to apply $DOCKER_DAEMON_JSON"
    fi
fi

################################################################################
# Grant the deploy user Docker access
################################################################################

log_info "Configuring Docker access for $DEPLOY_USER..."

if grep -qw docker <<<"$(id -nG "$DEPLOY_USER")"; then
    log_info "$DEPLOY_USER already in docker group"
else
    sudo usermod -aG docker "$DEPLOY_USER"
    log_success "$DEPLOY_USER added to docker group (takes effect at the next login)"
fi
log_warning "Membership of the docker group is root-equivalent on this host. Keep SSH key-only."

################################################################################
# Create the stack directory
################################################################################

log_info "Creating stack directory..."

# Owner-only: it holds the compose stack and its .env (secrets). Unlike ~/apps in the legacy flow,
# nothing on the host needs group access (containers read their code from images, data from volumes).
mkdir -p "$STACK_DIR"
chmod 700 "$STACK_DIR"
log_success "Stack directory ready: $STACK_DIR (700)"

################################################################################
# Configure Firewall (UFW)
################################################################################

log_info "Configuring firewall (UFW)..."

# Install UFW if not already installed
if ! command_exists ufw; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ufw
fi

# Check if firewall is already configured
if grep -q "Status: active" <<<"$(sudo ufw status)"; then
    log_info "Firewall already active"
else
    log_info "Setting up firewall rules..."

    # Set default policies
    sudo ufw default deny incoming
    sudo ufw default allow outgoing

    # Allow SSH (critical - don't lock yourself out!)
    sudo ufw allow OpenSSH

    # Allow HTTP and HTTPS for web traffic (published by the Traefik container)
    sudo ufw allow 80/tcp comment 'HTTP'
    sudo ufw allow 443/tcp comment 'HTTPS'

    # Enable firewall (--force to avoid interactive prompt)
    sudo ufw --force enable

    log_success "Firewall configured and enabled"
fi

# Show firewall status
log_info "Current firewall status:"
sudo ufw status numbered

log_warning "Ports published by Docker containers BYPASS UFW (Docker programs iptables directly)."
log_warning "The compose stack publishes only 80/443 (Traefik); never publish postgres or redis."

log_success "Firewall configured"

################################################################################
# SSH Hardening Check and Configuration
################################################################################

log_info "Hardening SSH configuration..."

# Safety check: verify the current user has a working SSH key before locking down.
# We test by checking that ~/.ssh/authorized_keys exists and is non-empty, which
# means key-based auth is available and disabling passwords won't lock us out.
if [ ! -s "$HOME/.ssh/authorized_keys" ]; then
    log_error "No SSH authorized_keys found for $USER. Aborting SSH hardening to prevent lockout."
    log_error "Add your public key to $HOME/.ssh/authorized_keys, then re-run."
    exit 1
fi

# sshd keeps the FIRST value it reads for a setting and reads the drop-ins in name order, so this file has
# to sort before cloud-init's 50-cloud-init.conf, which may say "PasswordAuthentication yes".
# Same drop-in as ruby_vps.sh: on a host it already hardened, nothing is written here.
SSH_DROP_IN="/etc/ssh/sshd_config.d/00-hardened.conf"
SSH_DROP_IN_OLD="/etc/ssh/sshd_config.d/99-hardened.conf"   # the name earlier versions used
SSH_DROP_IN_WRITTEN=false
SSH_DROP_IN_MOVED=false

if [ ! -f "$SSH_DROP_IN" ] && [ -f "$SSH_DROP_IN_OLD" ]; then
    log_info "Renaming $SSH_DROP_IN_OLD to $SSH_DROP_IN, so cloud-init's settings can't override it"
    sudo mv "$SSH_DROP_IN_OLD" "$SSH_DROP_IN"
    SSH_DROP_IN_MOVED=true
elif [ ! -f "$SSH_DROP_IN" ]; then
    sudo tee "$SSH_DROP_IN" > /dev/null <<'SSHEOF'
# Hardened SSH settings applied by docker_vps.sh (same settings as ruby_vps.sh)
# These override /etc/ssh/sshd_config and the drop-ins that sort after this one.
# Edit this file directly to adjust settings; it is NOT overwritten on re-runs.

PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
MaxAuthTries 3
LoginGraceTime 60
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no
# local = allow -L local port forwarding (debugging), block -R remote forwarding
AllowTcpForwarding local
SSHEOF
    sudo chmod 600 "$SSH_DROP_IN"
    SSH_DROP_IN_WRITTEN=true
else
    log_info "SSH drop-in already exists, skipping write: $SSH_DROP_IN"
fi

# Validate and apply on EVERY run, so a run that stopped after writing the drop-in still gets it applied
# by the next one. The unit is `ssh` on Debian/Ubuntu: Ubuntu 24.04's socket-activated ssh.service has no
# `sshd` alias. try-reload-or-restart does nothing while sshd isn't running, and the next connection then
# starts it with the new config.
if ! sudo sshd -t; then
    log_error "sshd config validation failed. Check $SSH_DROP_IN"
    if [ "$SSH_DROP_IN_WRITTEN" = true ]; then
        sudo rm -f "$SSH_DROP_IN"
        log_error "Removed the drop-in this run wrote; SSH is unchanged"
    elif [ "$SSH_DROP_IN_MOVED" = true ]; then
        sudo mv "$SSH_DROP_IN" "$SSH_DROP_IN_OLD"
        log_error "Renamed the drop-in back; SSH is unchanged"
    fi
    exit 1
fi
sudo systemctl try-reload-or-restart ssh

# Report what sshd really uses: a setting above the Include line in sshd_config still beats the drop-in
SSH_EFFECTIVE="$(sudo sshd -T)"
SSH_HARDENED=true
for setting in PasswordAuthentication KbdInteractiveAuthentication PermitRootLogin; do
    if ! grep -qix "$setting no" <<<"$SSH_EFFECTIVE"; then
        SSH_HARDENED=false
        log_warning "⚠️  $setting is still ON. Find the file that sets it, fix it and re-run:"
        log_warning "    sudo grep -ri $setting /etc/ssh/sshd_config /etc/ssh/sshd_config.d"
    fi
done
if [ "$SSH_HARDENED" = true ]; then
    log_success "SSH hardened: password auth off, root login off"
fi

if [ "$SSH_DROP_IN_WRITTEN" = true ] || [ "$SSH_DROP_IN_MOVED" = true ]; then
    echo ""
    log_warning "⚠️  IMPORTANT: Test SSH key login in a NEW terminal before closing this one!"
    log_warning "⚠️  If you get locked out, you can still access via VPS console."
    echo ""
    read -p "Press ENTER after you've confirmed SSH key login works..." -r
    echo ""
fi

if [ "$SSH_HARDENED" = true ]; then
    log_success "SSH security configuration complete"
fi

################################################################################
# Install fail2ban (Intrusion Prevention)
################################################################################

log_info "Installing fail2ban for intrusion prevention..."

if command_exists fail2ban-client; then
    # On a ruby_vps.sh host this keeps its jail.local (sshd + the Nginx jails) untouched.
    log_info "fail2ban already installed: $(fail2ban-client version)"
else
    log_info "Installing fail2ban..."
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends fail2ban

    log_info "Configuring fail2ban..."

    # Only the sshd jail: there is no host Nginx log to watch in the Docker flow, and fail2ban refuses
    # to start when an enabled jail's logpath is missing. (Traefik rate-limits HTTP itself; a jail on
    # its access log is a follow-up, see aronnax-dev/docs/DOCKER.md.)
    sudo tee /etc/fail2ban/jail.local > /dev/null <<'EOF'
[DEFAULT]
# Ban duration: 1 hour
bantime = 3600

# Time window to count failures: 10 minutes
findtime = 600

# Number of failures before ban
maxretry = 5

# Email alerts (configure if needed)
destemail = root@localhost
sendername = Fail2Ban
action = %(action_)s

[sshd]
enabled = true
port = ssh
filter = sshd
logpath = /var/log/auth.log
maxretry = 5
bantime = 3600
EOF

    # Enable and start fail2ban
    sudo systemctl enable fail2ban
    sudo systemctl start fail2ban

    log_success "fail2ban installed and configured"
    log_info "SSH brute-force protection: 5 failed attempts = 1 hour ban"
fi

log_success "Intrusion prevention configured"

################################################################################
# Configure Automatic Security Updates
################################################################################

log_info "Configuring automatic security updates..."

if grep -q unattended-upgrades <<<"$(dpkg -l)"; then
    log_info "unattended-upgrades already installed"
else
    log_info "Installing unattended-upgrades..."
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends unattended-upgrades apt-listchanges

    log_info "Configuring automatic security updates..."

    # Configure which updates to install
    sudo tee /etc/apt/apt.conf.d/50unattended-upgrades > /dev/null <<'EOF'
// Automatically upgrade packages from these origins
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
};

// Do not automatically upgrade these packages
Unattended-Upgrade::Package-Blacklist {
};

// Automatically remove unused kernel packages
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";

// Automatically remove unused dependencies
Unattended-Upgrade::Remove-Unused-Dependencies "true";

// Automatically reboot if required (disabled by default for safety)
Unattended-Upgrade::Automatic-Reboot "false";

// If automatic reboot is enabled, do it at this time
Unattended-Upgrade::Automatic-Reboot-Time "03:00";

// Enable logging
Unattended-Upgrade::SyslogEnable "true";

// Automatically fix interrupted dpkg
Unattended-Upgrade::AutoFixInterruptedDpkg "true";

// Split upgrade into smaller steps
Unattended-Upgrade::MinimalSteps "true";
EOF

    # Enable automatic updates
    sudo tee /etc/apt/apt.conf.d/20auto-upgrades > /dev/null <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
APT::Periodic::Unattended-Upgrade "1";
EOF

    # Enable and start the service
    sudo systemctl enable unattended-upgrades
    sudo systemctl start unattended-upgrades

    log_success "Automatic security updates enabled"
    log_info "Security patches will be installed daily"
    log_info "System will NOT automatically reboot (manual reboot required)"
fi

# Docker's packages come from its own apt repo, which 50unattended-upgrades doesn't cover. That file is
# left alone wherever the package is already installed (Ubuntu's cloud images, any ruby_vps.sh host), so
# Docker's origin goes into a file of its own; apt adds it to the list.
# Written only when absent: edit the file directly to adjust; it is NOT overwritten on re-runs.
DOCKER_UPGRADES_CONF="/etc/apt/apt.conf.d/52docker-unattended-upgrades"
if [ -f "$DOCKER_UPGRADES_CONF" ]; then
    log_info "Docker upgrades already configured, skipping write: $DOCKER_UPGRADES_CONF"
else
    sudo tee "$DOCKER_UPGRADES_CONF" > /dev/null <<'EOF'
// Docker Engine, containerd, compose (download.docker.com: Origin "Docker", Suite = codename).
// daemon.json's live-restore keeps containers running while dockerd restarts, but Docker doesn't
// guarantee it when an upgrade skips releases: check `docker ps` after one.
Unattended-Upgrade::Allowed-Origins {
    "Docker:${distro_codename}";
};
EOF
    log_success "Docker packages added to the automatic updates"
fi

log_success "Automatic security updates configured"

################################################################################
# Secure File Permissions
################################################################################

log_info "Setting secure file permissions..."

# Ensure .ssh directory has correct permissions
if [ -d "$HOME/.ssh" ]; then
    chmod 700 "$HOME/.ssh"
    chmod 600 "$HOME/.ssh"/* 2>/dev/null || true
fi

# Ensure shell config files are owner-only (no group or other access)
chmod 600 "$HOME/.bashrc" 2>/dev/null || true
chmod 600 "$HOME/.profile" 2>/dev/null || true

# The stack's secrets file, once it exists (see aronnax-dev/.env.production.example)
if [ -f "$STACK_DIR/aronnax-dev/.env" ]; then
    chmod 600 "$STACK_DIR/aronnax-dev/.env"
fi

log_success "File permissions configured"

################################################################################
# Cleanup
################################################################################

log_info "Cleaning up package manager cache..."
sudo apt-get autoremove -y -qq
sudo apt-get clean -qq

log_success "Cleanup completed"

################################################################################
# Installation Summary
################################################################################

echo ""
echo "=========================================================================="
echo -e "${GREEN}Docker Host Setup Complete!${NC}"
echo "=========================================================================="
echo ""
echo "Installed Components:"
echo "-------------------"
echo -e "${BLUE}Docker:${NC}        $(docker --version)"
echo -e "${BLUE}Compose:${NC}       $(sudo docker compose version)"
echo -e "${BLUE}Git:${NC}           $(git --version)"
echo ""
echo "Security Configuration:"
echo "---------------------"
echo -e "${BLUE}Firewall:${NC}      Active (SSH, HTTP, HTTPS allowed)"
echo -e "${BLUE}fail2ban:${NC}      Active (SSH brute-force protection)"
echo -e "${BLUE}Auto-Updates:${NC}  Enabled (security patches installed daily)"
echo -e "${BLUE}Docker logs:${NC}   Rotated (json-file, 10 MB x 5), live-restore on"
echo ""
echo "Next Steps:"
echo "----------"
echo "1. Log out and back in, so the docker group membership applies (check: docker ps)"
echo "2. Clone the stack and the apps into $STACK_DIR, then create the .env:"
echo "   see 'First-time setup' in aronnax-dev/docs/DOCKER.md"
echo "3. Deploy: cd $STACK_DIR/aronnax-dev && bin/docker-deploy"
echo ""

#!/usr/bin/env bash
#
# Turns a fresh Ubuntu VM into a headless machine for running coding agents:
# Claude Code, Codex, Antigravity, favo, T3 Code, Tailscale and GitHub CLI.
#
#   curl -fsSLO https://raw.githubusercontent.com/irwinarruda/dotfiles/main/setup-ai-vm.sh
#   bash setup-ai-vm.sh          asks what you want, installs, then signs you in
#   bash setup-ai-vm.sh --yes    installs everything with the defaults, no sign-ins
#
# Run it again whenever you like: what is already there is left alone, so a
# second run only does what is missing.
#
# What the installers print goes to ~/setup-ai-vm.log.
#
# T3CODE_CHANNEL  the T3 Code release to follow, stable or nightly (default)

# The log belongs to the user, so sudo does not need to write it.
# shellcheck disable=SC2024

readonly AgentsRepository='irwinarruda/.agents'
readonly ProjectRepositories=('irwinarruda/favo-cli' 'irwinarruda/the-chatbot-v2')
readonly ProjectsDirectory="$HOME/Documents/PRO"
readonly EditorRepository='irwinarruda/dotfiles'
readonly EditorDirectory="$HOME/Documents/CONFIGS/dotfiles"
readonly NodeMajor=24
# The version the config is used with on the other machines. It needs 0.12.
readonly NeovimVersion=0.12.6
readonly T3Port=3773
readonly LogFile="$HOME/setup-ai-vm.log"
readonly T3Channel="${T3CODE_CHANNEL:-nightly}"

export PATH="$HOME/.local/bin:$HOME/.bun/bin:$PATH"
# In a shell opened with sudo or su it is missing, or still the other user's,
# and systemctl --user fails.
XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR
USER="$(id -un)"

is_unattended=false
needs_reboot=false
failures=()

# ---------------------------------------------------------------- helpers

say() { printf '  %s\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*"; }
title() { printf '\n\033[1m%s\033[0m\n' "$*"; }

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

has() { command -v "$1" > /dev/null 2>&1; }

# say_version tool argument, which fails the step when the tool does not run.
say_version() {
  local version
  version="$("$@")"
  say "$1: ${version%%$'\n'*}"
}

# ask 'Question?' yes|no, where the second word is the default.
ask() {
  local answer hint='[y/N]'
  [[ "$2" == yes ]] && hint='[Y/n]'
  if $is_unattended; then
    [[ "$2" == yes ]]
    return
  fi
  read -r -p "  $1 $hint " answer
  [[ "${answer:-$2}" =~ ^[Yy] ]]
}

# ask_text 'Question' 'default', which prints the answer.
ask_text() {
  local answer=''
  $is_unattended || read -r -p "  $1${2:+ [$2]}: " answer
  printf '%s' "${answer:-$2}"
}

# Runs one step on its own, so a step that fails does not stop the others.
# Call it as a plain statement: bash ignores set -e inside an if or an &&.
step() {
  local name="$1"
  shift
  title "$name"
  (
    set -euo pipefail
    "$@"
  )
  # shellcheck disable=SC2181
  if [[ $? -ne 0 ]]; then
    warn "$name did not finish. The other steps go on. Details: $LogFile"
    failures+=("$name")
  fi
}

apt_install() {
  sudo env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
    apt-get -o DPkg::Lock::Timeout=300 install -y "$@" >> "$LogFile" 2>&1
}

# Ubuntu updates its own package lists in the background, and then this one fails.
apt_update() {
  local attempt
  for attempt in 1 2 3 4; do
    sudo apt-get update >> "$LogFile" 2>&1 && return
    ((attempt == 4)) || sleep 15
  done
  return 1
}

# add_apt_repository name key-url 'suite component' repository-url
add_apt_repository() {
  local download key="/etc/apt/keyrings/$1.asc"
  # The same repository twice, with two keys, breaks apt for the whole machine.
  if grep -rqsF "$4" /etc/apt/sources.list.d; then
    apt_update
    return
  fi
  # The keys come both armored and binary, and apt tells them apart by the name.
  download="$(mktemp)"
  curl -fsSL --retry 3 "$2" -o "$download"
  grep -q 'BEGIN PGP' "$download" || key="/etc/apt/keyrings/$1.gpg"
  sudo install -D -m 0644 "$download" "$key"
  rm -f "$download"
  echo "deb [arch=$(dpkg --print-architecture) signed-by=$key] $4 $3" |
    sudo tee "/etc/apt/sources.list.d/$1.list" > /dev/null
  apt_update
}

# Downloads an installer completely before running it, so a dropped connection
# never runs half of one.
run_installer() {
  local file
  file="$(mktemp)"
  curl -fsSL --retry 3 "$2" -o "$file"
  "$1" "$file" < /dev/null >> "$LogFile" 2>&1
  rm -f "$file"
}

ubuntu_codename() { (. /etc/os-release && echo "$VERSION_CODENAME"); }

# link target path, which keeps a real file that was there as a backup.
link() {
  mkdir -p "$(dirname "$2")"
  if [[ -e "$2" && ! -L "$2" ]]; then
    if [[ -s "$2" ]]; then
      mv "$2" "$2.bak.$(date +%Y%m%d-%H%M%S)"
      say "kept your old $2 as a .bak file"
    else
      rm -f "$2"
    fi
  fi
  ln -sfn "$1" "$2"
  say "$2 -> $1"
}

tailscale_state() { tailscale status --json 2> /dev/null | jq -r '.BackendState' 2> /dev/null; }
tailscale_name() { tailscale status --json | jq -r '.Self.DNSName | rtrimstr(".")'; }

# ------------------------------------------------------------- first checks

# Agents refuse to skip permissions as root, and T3 Code must not run as root.
# A VPS often gives you nothing else, so make a normal user and go on as them.
continue_as_normal_user() {
  local name home
  [[ -z "${SUDO_USER:-}" || "$SUDO_USER" == root ]] || fail "Run it as $SUDO_USER, without sudo. It asks for sudo when it needs it."
  title 'You are root'
  say 'The agents need a normal user. A new one gets sudo without a password, like'
  say 'the default user of a cloud image, and the SSH keys root has.'
  name="$(ask_text 'User to create or use' ubuntu)"
  [[ "$name" != root ]] || fail 'Pick a user other than root.'
  has sudo || { apt-get update -qq && apt-get install -y -qq sudo > /dev/null; } || fail 'Could not install sudo.'

  if ! id "$name" > /dev/null 2>&1; then
    adduser --disabled-password --gecos '' "$name" > /dev/null || fail "Could not create $name."
    echo "$name ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-$name"
    chmod 0440 "/etc/sudoers.d/90-$name"
  fi
  usermod -aG sudo "$name"
  if $is_unattended && ! sudo -iu "$name" sudo -n true 2> /dev/null; then
    fail "$name needs a password for sudo, and --yes cannot type it. Run this without --yes, or give $name sudo without a password."
  fi
  home="$(getent passwd "$name" | cut -d: -f6)"
  if [[ -s /root/.ssh/authorized_keys && ! -s "$home/.ssh/authorized_keys" ]]; then
    install -d -m 0700 -o "$name" -g "$name" "$home/.ssh"
    install -m 0600 -o "$name" -g "$name" /root/.ssh/authorized_keys "$home/.ssh/authorized_keys"
  fi
  # Starts the user's own systemd, which the T3 Code service needs.
  loginctl enable-linger "$name"
  install -m 0755 -o "$name" -g "$name" "$0" "$home/setup-ai-vm.sh"
  say "going on as $name, with a copy of this script in $home"
  exec sudo -iu "$name" env T3CODE_CHANNEL="$T3Channel" bash "$home/setup-ai-vm.sh" "$@"
}

check_machine() {
  grep -qs '^ID=ubuntu$' /etc/os-release || fail 'This script is for Ubuntu.'
  [[ "$(uname -m)" =~ ^(x86_64|aarch64)$ ]] || fail "The agents have no build for $(uname -m)."
  [[ -f "$0" ]] || fail 'Save this script to a file and run it from there: it asks questions, so it cannot come from a pipe.'
  $is_unattended || [[ -t 0 ]] || fail 'There is no terminal to ask you questions in. Use --yes to take the defaults.'
}

# --------------------------------------------------------------- questions

wants_docker=false
wants_swap=false
wants_tailscale=false
wants_tailscale_ssh=false
wants_t3_on_tailnet=false
tailscale_hostname=''
favo_accounts=''
projects=()

ask_everything() {
  local repository
  title 'What do you want on this machine?'
  say 'Everything is asked now. The sign-ins come at the end, all together.'
  say 'Always installed: Claude Code, Codex, Antigravity, favo, T3 Code, GitHub CLI,'
  say 'Node, nvm, Bun, Neovim with your config, and your .agents.'
  echo

  has docker || { ask 'Docker? the-chatbot-v2 runs its Postgres in it' yes && wants_docker=true; }

  if [[ -z "$(swapon --show --noheadings)" ]] &&
    (($(awk '/MemTotal/ { print $2 }' /proc/meminfo) < 8000000 && $(df --output=avail / | tail -1) > 15000000)); then
    ask 'Less than 8 GB of memory and no swap. Add 4 GB of swap?' yes && wants_swap=true
  fi

  if ask 'Tailscale?' yes; then
    wants_tailscale=true
    # A machine that is already on the tailnet keeps its name and its SSH: this
    # may be the only way in, and Tailscale SSH replaces the keys used there.
    if [[ ! "$(tailscale_state)" =~ ^(Running|Stopped)$ ]]; then
      tailscale_hostname="$(ask_text 'Name of this machine on the tailnet' "$(hostname -s)")"
      ask 'Let your tailnet open a shell here with Tailscale SSH?' yes && wants_tailscale_ssh=true
    fi
    ask 'Open T3 Code to your tailnet over HTTPS?' yes && wants_t3_on_tailnet=true
  fi

  favo_accounts="$(ask_text 'Extra favo accounts, separated by spaces, like: work client (empty for none)' '')"

  for repository in "${ProjectRepositories[@]}"; do
    if [[ -d "$ProjectsDirectory/${repository#*/}" ]] || ask "Clone $repository into ~/Documents/PRO?" yes; then
      projects+=("$repository")
    fi
  done
}

# ------------------------------------------------------------ installation

install_base() {
  local release
  # On its first boot a cloud VM is still running apt by itself.
  has cloud-init && { cloud-init status --wait > /dev/null 2>&1 || true; }
  apt_update
  apt_install ca-certificates curl git jq ripgrep fd-find unzip zip build-essential \
    python3 python3-pip python3-venv bubblewrap socat
  mkdir -p "$HOME/.local/bin"
  has fd || ln -sfn "$(command -v fdfind)" "$HOME/.local/bin/fd"
  # Ubuntu's own .profile does this, but not every image creates users with it.
  grep -qs '\.local/bin' "$HOME/.profile" || echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.profile"

  # Codex runs commands inside bubblewrap. Ubuntu 24.04 blocks it until this
  # profile is loaded, and newer releases already ship it.
  if [[ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2> /dev/null)" == 1 &&
    ! -e /etc/apparmor.d/bwrap-userns-restrict ]]; then
    apt_install apparmor-profiles
    sudo install -m 0644 /usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/
    sudo apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict
  fi
  release="$(. /etc/os-release && echo "$PRETTY_NAME")"
  say "$release is ready"
}

install_swap() {
  sudo fallocate -l 4G /swapfile
  sudo chmod 600 /swapfile
  sudo mkswap /swapfile > /dev/null
  sudo swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab > /dev/null
  say '4 GB of swap is on'
}

install_gh() {
  if ! has gh; then
    # Ubuntu's own gh is too old for the PR skills.
    add_apt_repository github-cli https://cli.github.com/packages/githubcli-archive-keyring.gpg 'stable main' https://cli.github.com/packages
    apt_install gh
  fi
  say_version gh --version
}

node_major() { node -p 'process.versions.node.split(".")[0]' 2> /dev/null || echo 0; }

# This Node is the one everything sees, services and agents included. nvm is
# only for the projects that ask for another version.
install_node() {
  if (($(node_major) < 22)); then
    add_apt_repository nodesource https://deb.nodesource.com/gpgkey/nodesource.gpg.key 'nodistro main' "https://deb.nodesource.com/node_$NodeMajor.x"
    apt_install nodejs
  fi
  say_version node --version
}

install_nvm() {
  local release
  if [[ ! -s "$HOME/.nvm/nvm.sh" ]]; then
    release="$(curl -fsSLI --retry 3 -o /dev/null -w '%{url_effective}' https://github.com/nvm-sh/nvm/releases/latest)"
    run_installer bash "https://raw.githubusercontent.com/nvm-sh/nvm/${release##*/}/install.sh"
    # Otherwise the first version you install silently becomes the default.
    bash -c '. "$HOME/.nvm/nvm.sh" && nvm alias default system' >> "$LogFile" 2>&1
  fi
  # .bashrc stops early when nobody is typing, so agents get nvm from here.
  if ! grep -qs 'nvm.sh' "$HOME/.profile"; then
    cat >> "$HOME/.profile" << 'EOF_PROFILE'

if [ -n "$BASH_VERSION" ] && [ -s "$HOME/.nvm/nvm.sh" ] && ! command -v nvm > /dev/null; then
  . "$HOME/.nvm/nvm.sh"
fi
EOF_PROFILE
  fi
  say "nvm $(bash -c '. "$HOME/.nvm/nvm.sh" && nvm --version')"
}

# Follows the Neovim part of the README next to this script.
install_neovim() {
  local machine download folder="$HOME/.local/opt/nvim-$NeovimVersion"
  apt_install golang-go default-jre-headless

  # Ubuntu's own Neovim is older than the 0.12 this config needs.
  if ! nvim -u NONE --headless '+if !has("nvim-0.12") | cquit | endif' +qa > /dev/null 2>&1; then
    machine="$(uname -m)"
    mkdir -p "$folder"
    curl -fsSL --retry 3 "https://github.com/neovim/neovim/releases/download/v$NeovimVersion/nvim-linux-${machine/aarch64/arm64}.tar.gz" |
      tar xz -C "$folder" --strip-components=1
    ln -sfn "$folder/bin/nvim" "$HOME/.local/bin/nvim"
  fi
  say_version nvim --version

  if ! has tree-sitter; then
    machine="$(dpkg --print-architecture)"
    download="$(mktemp)"
    curl -fsSL --retry 3 "https://github.com/tree-sitter/tree-sitter/releases/latest/download/tree-sitter-linux-${machine/amd64/x64}.gz" |
      gunzip > "$download"
    chmod 755 "$download"
    if "$download" --version >> "$LogFile" 2>&1; then
      mv "$download" "$HOME/.local/bin/tree-sitter"
    else
      warn 'Tree-sitter needs Ubuntu 24.04 or newer. Neovim works here, but without its syntax highlighting.'
    fi
  fi

  [[ -d "$EditorDirectory" ]] || git clone --quiet "https://github.com/$EditorRepository.git" "$EditorDirectory"
  link "$EditorDirectory/nvim" "$HOME/.config/nvim"
  # The plugins at the versions in lazy-lock.json. Lazy exits fine even when a
  # download failed, so the second command checks that all of them are there.
  nvim --headless '+Lazy! restore' +qa < /dev/null >> "$LogFile" 2>&1
  nvim --headless '+lua for _, plugin in ipairs(require("lazy").plugins()) do if not vim.uv.fs_stat(plugin.dir) then print("missing " .. plugin.name) vim.cmd.cquit() end end' +qa < /dev/null >> "$LogFile" 2>&1
}

install_bun() {
  has bun || run_installer bash https://bun.sh/install
  # In ~/.local/bin, so services and scripts find it without reading .bashrc.
  if [[ -x "$HOME/.bun/bin/bun" ]]; then
    ln -sfn "$HOME/.bun/bin/bun" "$HOME/.local/bin/bun"
    ln -sfn "$HOME/.bun/bin/bun" "$HOME/.local/bin/bunx"
  fi
  say_version bun --version
}

install_docker() {
  add_apt_repository docker https://download.docker.com/linux/ubuntu/gpg "$(ubuntu_codename) stable" https://download.docker.com/linux/ubuntu
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  sudo usermod -aG docker "$USER"
  say_version docker --version
}

install_agents_repository() {
  if [[ -d "$HOME/.agents/.git" ]]; then
    git -C "$HOME/.agents" pull --ff-only --quiet || warn 'Your .agents has changes of its own, so it was not updated.'
  elif [[ -e "$HOME/.agents" ]]; then
    warn 'Your .agents exists and is not a git clone, so nothing was linked to it.'
    return 1
  else
    git clone --quiet "https://github.com/$AgentsRepository.git" "$HOME/.agents"
  fi
  [[ -f "$HOME/.agents/AGENTS.md" ]]
}

# Codex and Antigravity read ~/.agents/skills by themselves. Claude Code does
# not, and it wants one link per skill: see the README of the .agents repository.
link_agents_repository() {
  local skill
  link "$HOME/.agents/AGENTS.md" "$HOME/.claude/CLAUDE.md"
  link "$HOME/.agents/AGENTS.md" "$HOME/.codex/AGENTS.md"
  link "$HOME/.agents/AGENTS.md" "$HOME/.gemini/GEMINI.md"

  if [[ -L "$HOME/.claude/skills" ]]; then
    say 'Your .claude/skills is already one link to a whole folder, so it was left alone'
    return
  fi
  mkdir -p "$HOME/.claude/skills"
  for skill in "$HOME"/.agents/skills/*/; do
    ln -sfn "${skill%/}" "$HOME/.claude/skills/" || warn "$(basename "$skill") was not linked: a folder with that name is there."
  done
  say "$(find "$HOME/.claude/skills" -maxdepth 1 -type l | wc -l) skills linked into ~/.claude/skills"
}

install_agents() {
  install_agents_repository
  link_agents_repository
}

install_claude() {
  has claude || run_installer bash https://claude.ai/install.sh
  say_version claude --version
}

install_codex() {
  has codex || CODEX_NON_INTERACTIVE=1 run_installer sh https://chatgpt.com/codex/install.sh
  say_version codex --version
}

install_antigravity() {
  has agy || run_installer bash https://antigravity.google/cli/install.sh
  say_version agy --version
}

install_favo() {
  local account
  has favo || run_installer bash https://favo.irwinarruda.com/install.sh
  say_version favo --version
  favo hooks install > /dev/null
  for account in $favo_accounts; do
    favo add "$account" || warn "favo did not add $account."
  done
}

install_t3() {
  local settings="$HOME/.t3/service.env"
  has t3 || T3CODE_CHANNEL="$T3Channel" run_installer sh https://t3.codes/install.sh
  say_version t3 --version

  sudo loginctl enable-linger "$USER"
  if ! systemctl --user is-active --quiet t3code; then
    # Only this machine can reach the port. Other devices come in through
    # Tailscale, so a VM with a public address does not show T3 Code to everyone.
    mkdir -p "$HOME/.t3"
    grep -qs '^T3CODE_HOST=' "$settings" || printf '\nT3CODE_HOST=127.0.0.1\n' >> "$settings"
    grep -qs '^T3CODE_PORT=' "$settings" || printf '\nT3CODE_PORT=%s\n' "$T3Port" >> "$settings"
    t3 service install >> "$LogFile" 2>&1
  fi
  # Chrome needs libraries and an AppArmor profile before agents can use it.
  sudo "$(command -v t3)" browser setup >> "$LogFile" 2>&1
}

install_tailscale() {
  if ! has tailscale; then
    add_apt_repository tailscale "https://pkgs.tailscale.com/stable/ubuntu/$(ubuntu_codename).noarmor.gpg" "$(ubuntu_codename) main" https://pkgs.tailscale.com/stable/ubuntu
    apt_install tailscale
  fi
  say_version tailscale version
}

add_projects() {
  local repository folder answer has_failed=false
  mkdir -p "$ProjectsDirectory"
  for repository in "${projects[@]}"; do
    folder="$ProjectsDirectory/${repository#*/}"
    [[ -d "$folder" ]] || git clone --quiet "https://github.com/$repository.git" "$folder"
    (cd "$folder" && bun install --frozen-lockfile >> "$LogFile" 2>&1) || has_failed=true
    answer="$(t3 project add "$folder" 2>&1)" || [[ "$answer" == *'already exists'* ]] || has_failed=true
    say "$folder"
  done
  ! $has_failed
}

# ---------------------------------------------------------------- sign-ins

login_github() {
  local name email
  if ! gh auth status > /dev/null 2>&1; then
    ask 'Sign in to GitHub?' yes || return 0
    gh auth login --hostname github.com --git-protocol https --web
  fi
  gh auth setup-git
  say "signed in as $(gh api user --jq .login)"

  if [[ -z "$(git config --global user.email)" ]]; then
    name="$(gh api user --jq '.name // .login')"
    # GitHub hides your email unless you made it public, so offer the private one.
    email="$(gh api user --jq '.email // "\(.id)+\(.login)@users.noreply.github.com"')"
    git config --global user.name "$(ask_text 'Name for your commits' "$name")"
    git config --global user.email "$(ask_text 'Email for your commits' "$email")"
  fi
  git config --global init.defaultBranch > /dev/null || git config --global init.defaultBranch main
}

# sign_in name 'command that checks' 'command that signs in'
sign_in() {
  if $2 > /dev/null 2>&1; then
    say 'already signed in'
  elif ask "Sign in to $1?" yes; then
    $3
  fi
}

login_claude() { sign_in 'Claude Code' 'claude auth status' 'claude auth login'; }
login_codex() { sign_in Codex 'codex login status' 'codex login --device-auth'; }
login_antigravity() { sign_in Antigravity 'agy login --status' 'agy login --no-browser'; }

login_favo_account() {
  ask "Sign in to $1 as $2?" yes || return 0
  # favo picks the sign-in that needs no browser here when it sees SSH.
  SSH_CONNECTION="${SSH_CONNECTION:-headless}" favo login "$1" "$2"
}

login_tailscale() {
  if [[ -z "$tailscale_hostname" ]]; then
    sudo tailscale up
    sudo tailscale set --operator="$USER"
  else
    # Always all three: "tailscale up" refuses to run if it is not told about a
    # setting that an earlier run changed.
    sudo tailscale up --operator="$USER" --hostname="$tailscale_hostname" --ssh="$wants_tailscale_ssh"
  fi
  say "this machine is $(tailscale_name)"
}

share_t3() {
  local served port
  port="$(sed -n 's/^T3CODE_PORT=//p' "$HOME/.t3/service.env" 2> /dev/null | tail -1 || true)"
  port="${port:-$T3Port}"
  served="$(tailscale serve status 2> /dev/null || true)"
  if [[ "$served" =~ (127\.0\.0\.1|localhost):$port([^0-9]|$) ]]; then
    say 'already shared'
  elif [[ "$served" == *'|--'* ]]; then
    warn 'Tailscale already serves something else here, so T3 Code was not added.'
    return 0
  else
    # On a tailnet without HTTPS yet, this prints a link to turn it on and waits.
    tailscale serve --bg "$port"
  fi
  say "T3 Code is at https://$(tailscale_name)"
  if ask 'Show a code to pair your phone or computer now? It lasts 5 minutes' yes; then
    t3 pair --tailscale
  fi
}

connect_favo_machines() {
  local machine
  say 'On your other computers, add this one with:'
  say "  favo machine add $USER@$(tailscale status --json | jq -r '.Self.DNSName | split(".")[0]')"
  for machine in $(ask_text 'Machines to control from this VM, like: me@laptop (empty for none)' ''); do
    favo machine add "$machine" || warn "favo did not add $machine."
  done
}

# ----------------------------------------------------------------- summary

signed() { if "$@" > /dev/null 2>&1; then echo 'signed in'; else echo 'not signed in'; fi; }

show_summary() {
  title 'Summary'
  has gh && say "GitHub CLI   $(signed gh auth status)"
  has claude && say "Claude Code  $(signed claude auth status)"
  has codex && say "Codex        $(signed codex login status)"
  has agy && say "Antigravity  $(signed agy login --status)"
  has tailscale && say "Tailscale    $(tailscale_state)"
  say "T3 Code      $(systemctl --user is-active t3code 2> /dev/null)"

  title 'Left for you'
  if ((${#failures[@]})); then
    warn "These did not finish: $(printf '%s; ' "${failures[@]}")run this again to retry them."
  fi
  say '- Open a new terminal, so your PATH is up to date.'
  say '- For the Neovim language servers, about 1.4 GB: nvim +MasonToolsInstallSync. C# also needs .NET, which is not here.'
  say '- T3 Code starts with Antigravity off, and signs in to it by itself: Settings, Providers.'
  $needs_reboot && say '- Reboot once, so T3 Code can use Docker: sudo reboot'
  $wants_tailscale && say '- Turn off key expiry for this machine, or it leaves the tailnet in months: https://login.tailscale.com/admin/machines'
  $wants_tailscale || say '- To reach T3 Code from other devices: t3 up'
  [[ " ${projects[*]} " == *the-chatbot-v2* ]] && say '- the-chatbot-v2 has no .env.development here. Copy it from another machine.'
  ((${#failures[@]} == 0))
}

# -------------------------------------------------------------------- main

main() {
  local account provider
  [[ "${1:-}" == --yes ]] && is_unattended=true
  check_machine
  [[ "$(id -u)" -ne 0 ]] || continue_as_normal_user "$@"
  # Not sudo -v: that asks for a password even when the user needs none.
  sudo true || fail "$USER needs sudo."

  ask_everything

  step 'Base packages' install_base
  if $wants_swap; then step 'Swap' install_swap; fi
  step 'GitHub CLI' install_gh
  step 'Node' install_node
  step 'nvm' install_nvm
  step 'Neovim' install_neovim
  step 'Bun' install_bun
  if $wants_docker; then
    step 'Docker' install_docker
    needs_reboot=true
  fi
  step 'Claude Code' install_claude
  step 'Codex' install_codex
  step 'Antigravity' install_antigravity
  step 'Your .agents' install_agents
  step 'favo' install_favo
  if $wants_tailscale; then step 'Tailscale' install_tailscale; fi
  step 'T3 Code' install_t3
  if ((${#projects[@]})); then step 'Projects' add_projects; fi

  if ! $is_unattended; then
    title 'Installed. Now the sign-ins: each one gives you a link or a code.'
    say 'Press Ctrl+C to give up on one and go to the next.'
    trap ':' INT
    step 'Sign in: GitHub' login_github
    step 'Sign in: Claude Code' login_claude
    step 'Sign in: Codex' login_codex
    step 'Sign in: Antigravity' login_antigravity
    for account in $favo_accounts; do
      for provider in claude codex agy; do
        step "Sign in: $provider as $account" login_favo_account "$provider" "$account"
      done
    done
    if $wants_tailscale; then
      step 'Sign in: Tailscale' login_tailscale
      if [[ "$(tailscale_state)" == Running ]]; then
        if $wants_t3_on_tailnet; then step 'T3 Code on your tailnet' share_t3; fi
        step 'favo on your tailnet' connect_favo_machines
      fi
    fi
  fi

  show_summary
}

# On the last line, so a half-downloaded copy of this script runs nothing.
main "$@"

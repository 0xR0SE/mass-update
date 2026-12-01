#!/usr/bin/env bash
set -uo pipefail

AGENT_SOCK="${SSH_AUTH_SOCK:-$HOME/.ssh/agent.sock}"
if [[ -S "$HOME/.ssh/agent.sock" ]]; then
  export SSH_AUTH_SOCK="$HOME/.ssh/agent.sock"
  AGENT_SOCK="$HOME/.ssh/agent.sock"
fi

LOG_DIR="$HOME/update-logs/$(date +%Y-%m-%d_%H-%M-%S)"
mkdir -p "$LOG_DIR"

cleanup() {
  unset SUDO_PASS SSHPASS
  tput cnorm 2>/dev/null || true
}
trap cleanup EXIT INT TERM

read -r -s -p "Enter sudo/doas password: " SUDO_PASS
echo ""
read -r -s -p "Enter SSH password for internal devices: " LOCAL_SSH_PASS
echo ""

export SSHPASS="${LOCAL_SSH_PASS:-$SUDO_PASS}"
unset LOCAL_SSH_PASS

HOST_ORDER=(
  "router"
  "accesspoint"
  "pihole"
  "spacerock"
  "meteorite"
  "md1"
  "rrwh"
  "rrms"
  "nl1"
  "hi"
)

declare -A HOSTS=(
  ["router"]="openwrt"
  ["accesspoint"]="debian-sudo"
  ["pihole"]="debian-root"
  ["spacerock"]="debian-full-doas"
  ["meteorite"]="debian-doas"
  ["md1"]="proxmox-root"
  ["rrwh"]="debian-doas"
  ["rrms"]="debian-root"
  ["nl1"]="debian-root"
  ["hi"]="alpine-root"
)

declare -A AUTH_METHOD=(
  ["router"]="pass"
  ["accesspoint"]="pass"
  ["pihole"]="pass"
  ["spacerock"]="pass"
  ["meteorite"]="pass"
  ["md1"]="key"
  ["rrwh"]="key"
  ["rrms"]="key"
  ["nl1"]="key"
  ["hi"]="key"
)

declare -A NO_REBOOT=(
  ["md1"]=1
  ["router"]=1
  ["accesspoint"]=1
  ["pihole"]=1
  ["spacerock"]=1
  ["meteorite"]=1
)

declare -A NO_SERVICE_RESTART=(
  ["accesspoint"]=1
)

build_remote_script() {
  local profile="$1"
  local allow_reboot="$2"
  local allow_svc_restart="$3"

  if [[ "$profile" == "openwrt" ]]; then
    cat <<'EOF'
echo "__PROG__:20:Updating apk index..."
apk update || exit 1
echo "__PROG__:60:Upgrading packages..."
apk upgrade --available || exit 1
echo "__PROG__:100:Done"
EOF
    return
  fi

  if [[ "$profile" == "alpine-root" ]]; then
    cat <<EOF
echo "__PROG__:15:Updating apk index..."
apk update || exit 1
echo "__PROG__:50:Upgrading packages..."
apk upgrade --available || exit 1
echo "__PROG__:100:Done"

KERNEL_UPDATED=0
RUNNING_KVER=\$(uname -r)
[ ! -d "/lib/modules/\$RUNNING_KVER" ] && KERNEL_UPDATED=1
INSTALLED_KPKG=\$(apk list -I 2>/dev/null | grep -E "^linux-(lts|virt|edge|rpi)-[0-9]" | head -n 1 | awk '{print \$1}')
if [ -n "\$INSTALLED_KPKG" ]; then
  PKG_VER=\$(echo "\$INSTALLED_KPKG" | sed -E 's/^linux-[a-z]+-([0-9]+\.[0-9]+\.[0-9]+)-r([0-9]+).*/\1-\2/')
  case "\$RUNNING_KVER" in
    "\$PKG_VER"*) ;;
    *) KERNEL_UPDATED=1 ;;
  esac
fi

if [ "\$KERNEL_UPDATED" -eq 1 ]; then
  if [ "$allow_reboot" = "yes" ]; then
    echo ">>> KERNEL UPDATED - REBOOTING <<<"
    nohup sh -c "sleep 3 && reboot" >/dev/null 2>&1 &
  else
    echo ">>> KERNEL UPDATED - AUTO-REBOOT SKIPPED (EXCLUDED) <<<"
  fi
fi
EOF
    return
  fi

  local apt_mode="upgrade"
  [[ "$profile" == "debian-full-doas" ]] && apt_mode="full-upgrade"
  [[ "$profile" == "proxmox-root" ]] && apt_mode="dist-upgrade"

  cat <<EOF
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=l
export NEEDRESTART_SUSPEND=1
ALLOW_REBOOT="$allow_reboot"
ALLOW_SVC_RESTART="$allow_svc_restart"

WAIT_SECS=0
while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
  [ "\$WAIT_SECS" -eq 0 ] && echo ">>> Waiting for existing apt/dpkg process to finish... <<<"
  if [ "\$WAIT_SECS" -ge 15 ]; then
    echo ">>> Stale apt/dpkg process detected after 15s; cleaning up <<<"
    fuser -k -9 /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1 || true
    sleep 2
    rm -f /var/lib/apt/lists/lock /var/cache/apt/archives/lock /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend
    dpkg --configure -a
    break
  fi
  sleep 3
  WAIT_SECS=\$((WAIT_SECS + 3))
done

echo "__PROG__:5:Updating package lists..."
apt-get -o DPkg::Lock::Timeout=30 update || exit 1

echo "__PROG__:15:Calculating upgrade..."
exec 3> >(awk -F: '
  /^pmstatus:/ || /^dlstatus:/ {
    pct = int(\$3)
    if (\$1 == "dlstatus") scaled = 15 + int(pct * 0.30)
    else scaled = 45 + int(pct * 0.48)
    msg = \$4
    gsub(/^[ \t]+|[ \t]+$/, "", msg)
    printf "__PROG__:%d:%s\n", scaled, msg
    fflush()
  }
')
apt-get -o APT::Status-Fd=3 -o DPkg::Lock::Timeout=30 \
  -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
  $apt_mode -y
RC=\$?
exec 3>&-
[ "\$RC" -ne 0 ] && exit "\$RC"

echo "__PROG__:95:Removing unused packages..."
apt-get -o DPkg::Lock::Timeout=30 autoremove -y || exit 1

KERNEL_UPDATED=0
if [ -f /var/run/reboot-required.pkgs ] && grep -qE "^linux-image-" /var/run/reboot-required.pkgs; then
  KERNEL_UPDATED=1
fi
LATEST_VMLINUZ=\$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n 1)
if [ -n "\$LATEST_VMLINUZ" ] && [ "\$LATEST_VMLINUZ" != "\$(uname -r)" ]; then
  KERNEL_UPDATED=1
fi

RESTARTED_SVCS=0
if [ "\$ALLOW_SVC_RESTART" = "yes" ] && command -v needrestart >/dev/null 2>&1; then
  echo "__PROG__:98:Checking needrestart..."
  NR_OUT=\$(needrestart -b 2>/dev/null || true)
  if echo "\$NR_OUT" | grep -qE "^NEEDRESTART-KSTA:\s*3"; then
    KERNEL_UPDATED=1
  fi
  if [ "\$KERNEL_UPDATED" -eq 0 ] || [ "\$ALLOW_REBOOT" != "yes" ]; then
    SVCS=\$(echo "\$NR_OUT" | awk '/^NEEDRESTART-SVC:/ {print \$2}' | grep -Ev '^(dbus|systemd-|ssh|sshd|networking|NetworkManager|hostapd|wpa_supplicant|dnsmasq|dhcpcd|pve|qemu|lxc|docker|containerd|pihole-FTL|getty@|user@)' || true)
    if [ -n "\$SVCS" ]; then
      for svc in \$SVCS; do
        echo ">>> Restarting outdated service: \$svc <<<"
        if systemctl restart "\$svc" 2>/dev/null; then
          RESTARTED_SVCS=\$((RESTARTED_SVCS + 1))
        fi
      done
    fi
  fi
fi
[ "\$RESTARTED_SVCS" -gt 0 ] && echo ">>> RESTARTED \$RESTARTED_SVCS SERVICE(S) <<<"

echo "__PROG__:100:Done"
if [ "\$KERNEL_UPDATED" -eq 1 ]; then
  if [ "\$ALLOW_REBOOT" = "yes" ]; then
    echo ">>> KERNEL UPDATED - REBOOTING <<<"
    nohup sh -c "sleep 3 && reboot" >/dev/null 2>&1 &
  else
    echo ">>> KERNEL UPDATED - AUTO-REBOOT SKIPPED (EXCLUDED) <<<"
  fi
elif [ -f /var/run/reboot-required ]; then
  echo ">>> NON-KERNEL REBOOT REQUIRED <<<"
fi
EOF
}

make_bar() {
  local pct="$1"
  local width=20
  (( pct < 0 )) && pct=0
  (( pct > 100 )) && pct=100
  local filled=$(( pct * width / 100 ))
  local empty=$(( width - filled ))
  local bar_fill=""
  local bar_empty=""
  (( filled > 0 )) && printf -v bar_fill "%${filled}s" "" && bar_fill="${bar_fill// /#}"
  (( empty > 0 )) && printf -v bar_empty "%${empty}s" "" && bar_empty="${bar_empty// /.}"
  printf "[%s%s] %3d%%" "$bar_fill" "$bar_empty" "$pct"
}

TOTAL=${#HOST_ORDER[@]}
echo "Starting parallel updates across $TOTAL hosts..."
echo "Logs saved to: $LOG_DIR"
echo "--------------------------------------------------------------------------------"

declare -A PIDS

for host in "${HOST_ORDER[@]}"; do
  profile="${HOSTS[$host]}"
  auth="${AUTH_METHOD[$host]}"
  [[ -n "${NO_REBOOT[$host]+x}" ]] && allow_reboot="no" || allow_reboot="yes"
  [[ -n "${NO_SERVICE_RESTART[$host]+x}" ]] && allow_svc_restart="no" || allow_svc_restart="yes"

  b64_payload=$(build_remote_script "$profile" "$allow_reboot" "$allow_svc_restart" | base64 -w 0)
  log_file="$LOG_DIR/${host}.log"

  case "$profile" in
    openwrt)
      remote_exec="echo '$b64_payload' | base64 -d | sh"
      ;;
    *-sudo)
      remote_exec="sudo -S -p '' bash -c \"echo '$b64_payload' | base64 -d | bash\""
      ;;
    *-doas)
      remote_exec="doas bash -c \"echo '$b64_payload' | base64 -d | bash\""
      ;;
    *)
      remote_exec="echo '$b64_payload' | base64 -d | bash"
      ;;
  esac

  if [[ "$auth" == "pass" ]]; then
    if [[ "$profile" == *-sudo ]]; then
      (
        printf '%s\n' "$SUDO_PASS" | sshpass -e ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$host" "$remote_exec" >"$log_file" 2>&1
      ) &
    elif [[ "$profile" == *-doas ]]; then
      (
        { sleep 2; printf '%s\n' "$SUDO_PASS"; } | sshpass -e ssh -tt -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$host" "$remote_exec" >"$log_file" 2>&1
      ) &
    else
      (
        sshpass -e ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$host" "$remote_exec" >"$log_file" 2>&1
      ) &
    fi
  else
    if [[ "$profile" == *-sudo ]]; then
      (
        printf '%s\n' "$SUDO_PASS" | ssh -o BatchMode=yes -o IdentityAgent="$AGENT_SOCK" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$host" "$remote_exec" >"$log_file" 2>&1
      ) &
    elif [[ "$profile" == *-doas ]]; then
      (
        printf '%s\n' "$SUDO_PASS" | ssh -tt -o BatchMode=yes -o IdentityAgent="$AGENT_SOCK" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$host" "$remote_exec" >"$log_file" 2>&1
      ) &
    else
      (
        ssh -o BatchMode=yes -o IdentityAgent="$AGENT_SOCK" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "$host" "$remote_exec" >"$log_file" 2>&1
      ) &
    fi
  fi
  PIDS["$host"]=$!
done

sleep 3
unset SUDO_PASS SSHPASS

tput civis 2>/dev/null || true
for _ in "${HOST_ORDER[@]}"; do
  echo ""
done

declare -A EXIT_CODES
FAILED=0

while true; do
  ALL_DONE=1
  printf "\033[%dA" "$TOTAL"

  for host in "${HOST_ORDER[@]}"; do
    pid="${PIDS[$host]}"
    log_file="$LOG_DIR/${host}.log"

    if kill -0 "$pid" 2>/dev/null; then
      ALL_DONE=0
      last_prog=$(grep -a "__PROG__:" "$log_file" 2>/dev/null | tail -n 1 || true)
      if [[ -n "$last_prog" ]]; then
        pct="${last_prog#*__PROG__:}"
        pct="${pct%%:*}"
        msg="${last_prog#*__PROG__:*:}"
        msg="${msg//$'\r'/}"
      elif grep -aq "Waiting for existing apt" "$log_file" 2>/dev/null; then
        pct=2
        msg="Waiting on dpkg lock..."
      else
        pct=0
        msg="Connecting..."
      fi
      bar=$(make_bar "$pct")
      printf "\r\033[K%-13s %s  %.42s\n" "$host" "$bar" "$msg"
    else
      if [[ -z "${EXIT_CODES[$host]+x}" ]]; then
        if wait "$pid"; then
          EXIT_CODES["$host"]=0
        else
          EXIT_CODES["$host"]=$?
          FAILED=$((FAILED + 1))
        fi
      fi

      rc="${EXIT_CODES[$host]}"
      if [[ "$rc" -eq 0 ]]; then
        bar=$(make_bar 100)
        svc_note=""
        if grep -aq "RESTARTED .* SERVICE(S)" "$log_file"; then
          svc_count=$(grep -aoE "RESTARTED [0-9]+ SERVICE\(S\)" "$log_file" | tail -n 1 | awk '{print $2}')
          svc_note=" (${svc_count} svc restarted)"
        fi

        if grep -aq "KERNEL UPDATED - REBOOTING" "$log_file"; then
          status_txt="OK - REBOOTING (kernel updated)"
        elif grep -aq "AUTO-REBOOT SKIPPED" "$log_file"; then
          status_txt="OK - REBOOT SKIPPED${svc_note}"
        elif grep -aq "NON-KERNEL REBOOT REQUIRED" "$log_file"; then
          status_txt="OK - REBOOT PENDING${svc_note}"
        else
          status_txt="OK${svc_note}"
        fi
        printf "\r\033[K%-13s %s  %s\n" "$host" "$bar" "$status_txt"
      else
        bar=$(make_bar 0)
        printf "\r\033[K%-13s [!!!!!! FAILED !!!!!!]  see %s.log\n" "$host" "$host"
      fi
    fi
  done

  [[ "$ALL_DONE" -eq 1 ]] && break
  sleep 0.4
done

tput cnorm 2>/dev/null || true
echo "--------------------------------------------------------------------------------"
echo "Completed with $FAILED failure(s). Logs: $LOG_DIR"
exit "$FAILED"
#!/usr/bin/env bash
set -euo pipefail

TS="$(date +%F_%H-%M-%S)"
HOST="$(hostname -s 2>/dev/null || hostname)"
OUTDIR="${OUTDIR:-/root/audit-${HOST}-${TS}}"
REPORT="${OUTDIR}/report.txt"

mkdir -p "$OUTDIR"

# Pretty printing
say() { echo -e "\n===== $* =====\n" | tee -a "$REPORT"; }
run() {
  local cmd="$*"
  echo "\$ $cmd" | tee -a "$REPORT"
  bash -lc "$cmd" 2>&1 | tee -a "$REPORT"
}

need_cmd() { command -v "$1" >/dev/null 2>&1; }

say "META"
run "date; uname -a; whoami; uptime"

say "CPU/MEM QUICK"
run "free -h"
run "vmstat 1 5 || true"

say "DISK"
run "df -h"
run "df -i || true"
run "lsblk -f || true"

say "IOSTAT"
if need_cmd iostat; then
  run "iostat -xz 1 5"
else
  run "echo 'iostat not found. Install: apt-get update && apt-get install -y sysstat (or yum install sysstat)'"
fi

say "TOP PROCESSES (10)"
if need_cmd ps; then
  run "ps -eo pid,ppid,cmd,%cpu,%mem --sort=-%cpu | head -n 15"
  run "ps -eo pid,ppid,cmd,%cpu,%mem --sort=-%mem | head -n 15"
fi

say "DOCKER: BASIC"
if need_cmd docker; then
  run "docker version || true"
  run "docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'"
  run "docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'"

  say "DOCKER: STATS SNAPSHOT"
  run "docker stats --no-stream || true"

  say "DOCKER: SPACE"
  run "docker system df || true"
  run "docker system df -v | head -n 120 || true"

  say "DOCKER: /var/lib/docker SIZE"
  run "du -xhd1 /var/lib/docker | sort -hr | head -n 30 || true"
  run "du -xhd2 /var/lib/docker/volumes | sort -hr | head -n 30 || true"

  say "DOCKER: VOLUMES LIST"
  run "docker volume ls || true"

  say "SERVICE HEALTHCHECKS (localhost)"
  if need_cmd curl; then
    run "curl -sS -o /dev/null -w 'grafana %{http_code} %{time_total}\n' http://127.0.0.1:3000/login || true"
    run "curl -sS -o /dev/null -w 'loki   %{http_code} %{time_total}\n' http://127.0.0.1:3100/ready || true"
    run "curl -sS -o /dev/null -w 'influx  %{http_code} %{time_total}\n' http://127.0.0.1:8086/health || true"
  else
    run "echo 'curl not found'"
  fi

  say "CONTAINER LOGS (last 2h, tail 200)"
  for name in grafana-stack-grafana-1 grafana-stack-loki-1 grafana-stack-influxdb-1 grafana-stack-caddy-1 grafana-stack-api-1; do
    echo -e "\n--- logs: $name ---" | tee -a "$REPORT"
    run "docker logs --since 2h $name 2>/dev/null | tail -n 200 || echo 'no logs / container not found'"
  done

  say "GRAFANA INTERNAL CHECKS"
  if docker ps --format '{{.Names}}' | grep -q '^grafana-stack-grafana-1$'; then
    run "docker exec -it grafana-stack-grafana-1 sh -lc 'env | sort | grep -iE \"GF_DATABASE|GF_SERVER|GF_SECURITY|GF_RENDERING|GF_INSTALL_PLUGINS\" || true'"
    run "docker exec -it grafana-stack-grafana-1 sh -lc 'ls -lah /var/lib/grafana || true'"
    run "docker exec -it grafana-stack-grafana-1 sh -lc 'test -f /var/lib/grafana/grafana.db && du -h /var/lib/grafana/grafana.db || true'"
  fi

  say "LOKI MOUNTS + READY"
  if docker ps -a --format '{{.Names}}' | grep -q '^grafana-stack-loki-1$'; then
    if need_cmd jq; then
      run "docker inspect grafana-stack-loki-1 --format '{{json .Mounts}}' | jq . || true"
    else
      run "docker inspect grafana-stack-loki-1 --format '{{json .Mounts}}' || true"
    fi
  fi

else
  run "echo 'docker not found'"
fi

say "WARNINGS SUMMARY (heuristics)"
# Not Up containers
if need_cmd docker; then
  echo -e "\n-- containers not Up --" | tee -a "$REPORT"
  docker ps -a --format '{{.Names}} {{.Status}}' | awk '$2 != "Up" {print}' | tee -a "$REPORT" || true

  # Loki ready check from last curl if possible (simple)
  if need_cmd curl; then
    code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3100/ready || true)"
    if [[ "$code" != "200" ]]; then
      echo "WARN: Loki /ready is $code (expected 200). This can break dashboards/log queries." | tee -a "$REPORT"
    fi
  fi

  # Grafana sqlite presence
  if docker ps --format '{{.Names}}' | grep -q '^grafana-stack-grafana-1$'; then
    if docker exec grafana-stack-grafana-1 sh -lc 'test -f /var/lib/grafana/grafana.db' >/dev/null 2>&1; then
      echo "NOTE: Grafana uses sqlite (/var/lib/grafana/grafana.db). On slow disks or high load it may lag." | tee -a "$REPORT"
    fi
  fi
fi

say "DONE"
echo "Report: $REPORT"
echo "Dir:    $OUTDIR"

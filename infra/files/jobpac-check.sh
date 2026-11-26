#!/bin/bash
# Connectivity check: this host (10.100.10.x) -> JobPac DB via AWS VGW -> Sophos
# Usage: jobpac-check.sh [target_ip] [tcp_port_for_traceroute]
DB=${1:-10.128.13.219}
TPORT=${2:-449}
echo "Date      : $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "Source IP : $(hostname -I)"
echo "Target    : $DB"
echo "Route     : $(ip route get "$DB" | head -1)"
echo
echo "--- ICMP ping ---"
ping -c 4 -W 3 "$DB"
echo
echo "--- TCP ports ---"
for p in 449 8471 8476; do
  if timeout 5 bash -c "</dev/tcp/$DB/$p" 2>/dev/null; then echo "TCP $p OPEN"; else echo "TCP $p FAIL (timeout/refused)"; fi
done
echo
echo "--- Traceroute: ICMP (TTL via ping) ---"
for ttl in 1 2 3 4 5 6; do
  out=$(ping -n -c 1 -W 2 -t "$ttl" "$DB" 2>&1)
  if echo "$out" | grep -q "bytes from $DB"; then echo "$ttl  $DB  REPLY"; break
  elif echo "$out" | grep -q "Time to live exceeded"; then echo "$ttl  $(echo "$out" | sed -n 's/^From \([0-9.]*\).*/\1/p' | head -1)"
  else echo "$ttl  *"; fi
done
echo
echo "--- Traceroute: UDP (tracepath) ---"
tracepath -n -m 6 "$DB" 2>/dev/null | head -8
echo
echo "--- Traceroute: TCP SYN to port $TPORT ---"
sudo python3 /usr/local/bin/tcp-traceroute.py "$DB" "$TPORT" 8 1.5

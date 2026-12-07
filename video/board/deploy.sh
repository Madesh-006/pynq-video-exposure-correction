#!/bin/bash
# laptop side control of the video server on the pynq
#   video/board/deploy.sh up [design]   copy bitstream + server, start it, wait for READY (design: ec_dma)
#   video/board/deploy.sh down          stop the server (do this before handing the board back to RIS)
#   video/board/deploy.sh status | log
# only ever touches /home/xilinx/exposure_video on the board. refuses to start while the RIS server
# (ris_server.py) is running. the RIS bring-up (full_protocol/pynq_up.sh) reloads its own bitstream,
# so nothing has to be restored for RIS, just run 'down' first.
set -u
IP=${PYNQ_IP:-192.168.2.99}; PASS=${PYNQ_PASSWORD:-xilinx}; KEY="$HOME/.ssh/pynq_ed25519"
REMOTE=/home/xilinx/exposure_video; PORT=6100
here="$(cd "$(dirname "$0")" && pwd)"; video="$(dirname "$here")"
SSH=(ssh -i "$KEY" -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR xilinx@"$IP")
rsudo() { "${SSH[@]}" "echo '$PASS' | sudo -S -p '' sh -c \"$1\""; }
ris_running() { "${SSH[@]}" "pgrep -f '^[^ ]*python[^ ]* .*ris_server[.]py' >/dev/null"; }
server_pat="^[^ ]*python[^ ]* ec_server[.]py"

case "${1:-}" in
  up)
    design=${2:-ec_dma}
    bit="$video/build/$design/out/$design.bit"
    [ -f "$bit" ] || { echo "no bitstream $bit (video/vivado/build.sh $design)"; exit 1; }
    ping -c1 -W2 "$IP" >/dev/null || { echo "board not reachable at $IP (nmcli con up pynq-link?)"; exit 1; }
    if ris_running; then echo "RIS server is running on the board, not touching it"; exit 1; fi
    "${SSH[@]}" "mkdir -p $REMOTE" || exit 1
    scp -q -i "$KEY" -o LogLevel=ERROR "$bit" "${bit%.bit}.hwh" "$here/ec_server.py" xilinx@"$IP":$REMOTE/ || exit 1
    rsudo "pkill -f '$server_pat'; sleep 0.5; cd $REMOTE && rm -f server.log && nohup python3 ec_server.py --bit $design.bit --port $PORT > server.log 2>&1 &"
    for i in $(seq 1 60); do
      log=$("${SSH[@]}" "cat $REMOTE/server.log 2>/dev/null")
      if echo "$log" | grep -q '^READY'; then echo "$log" | grep '^READY'; exit 0; fi
      if echo "$log" | grep -q -E '^ERROR|Traceback'; then echo "$log" | tail -15; exit 1; fi
      sleep 0.5
    done
    echo "no READY after 30 s"; "${SSH[@]}" "tail -15 $REMOTE/server.log"; exit 1 ;;
  down)
    rsudo "pkill -f '$server_pat'; true"; sleep 0.5
    if "${SSH[@]}" "pgrep -f '$server_pat' >/dev/null"; then echo "server still running"; exit 1; fi
    if ! ris_running; then   # give the dma buffers back (pynq 2.4 keeps cma of ended processes)
      rsudo "cd $REMOTE && python3 ec_server.py --release-cma" | grep -v '^\[sudo\]'
    fi
    echo "video server stopped" ;;
  status)
    "${SSH[@]}" "pgrep -af '$server_pat' || echo 'video server not running'; pgrep -af '^[^ ]*python[^ ]* .*ris_server[.]py' && echo '(RIS server running)'; true" ;;
  log)
    "${SSH[@]}" "tail -${2:-30} $REMOTE/server.log" ;;
  *)
    sed -n '2,8p' "$0"; exit 64 ;;
esac

#!/usr/bin/env bash
# Runs INSIDE the virtual machine made by vm.sh. Every line of the result says PASS or FAIL.
set -uo pipefail
[ "$(hostname)" = care-test ] || { echo "Only inside the test machine."; exit 1; }
F=0; test_() { if eval "$2" >/dev/null 2>&1; then echo "PASS  $1"; else echo "FAIL  $1"; F=1; fi; }
C=~/homelab/stacks/demo/docker-compose.yml; L=/var/log/server-care/last.log
data() { docker compose -f "$C" exec -T app cat /data/log 2>/dev/null </dev/null; }
newest() { echo "{\"tag_name\": \"v$1\"}" > ~/api/repos/demo/demo/releases/latest; }
docker_version() { dpkg-query -W -f '${Version}' docker-ce; }

# --- a small server: a registry, one stack with data, a local "GitHub", a fake Telegram, a backup
mkdir -p ~/homelab/stacks/demo ~/homelab/scripts/alerting ~/api/repos/demo/demo/releases ~/backups/"$(date +%F)"
printf '#!/bin/sh\necho "$@" >> ~/messages.txt\n' > ~/homelab/scripts/alerting/notify-failure.sh; chmod +x ~/homelab/scripts/alerting/notify-failure.sh
printf 'POLL=1\nTRIES=6\nRELEASES_API=http://127.0.0.1:8000\nREPO[localhost:5000/demo]=demo/demo\n' | sudo tee /etc/server-care.conf >/dev/null
export XDG_RUNTIME_DIR=/run/user/1000; systemd-run --user --quiet --unit=fake-api python3 -m http.server -b 127.0.0.1 -d "$HOME/api" 8000
docker run -d --name registry --restart unless-stopped -p 127.0.0.1:5000:5000 registry:2 >/dev/null 2>&1
image() { printf 'FROM valkey/valkey:9-alpine\nCMD ["sh","-c","%s"]\n' "$2" | docker build -q -t localhost:5000/demo:"$1" - >/dev/null; docker push -q localhost:5000/demo:"$1" >/dev/null; }
image 1.0.0 'echo one >> /data/log; exec sleep infinity'; image 2.0.0 'echo BROKEN > /data/log; exit 1'; image 3.0.0 'echo three >> /data/log; exec sleep infinity'
docker rmi localhost:5000/demo:2.0.0 localhost:5000/demo:3.0.0 >/dev/null
printf 'services:\n  app:\n    image: localhost:5000/demo:1.0.0   # first\n    restart: unless-stopped\n    volumes:\n      - data:/data\nvolumes:\n  data:\n' > "$C"
docker compose -f "$C" up -d >/dev/null 2>&1; newest 2.0.0
sudo bash ~/server-care.sh install

echo "--- report"
server-care > ~/r1 2>&1
test_ "sees the waiting packages" "grep -q 'packages can be updated' ~/r1"
test_ "sees the newer image" "grep -q 'demo:1.0.0 → 2.0.0' ~/r1"
test_ "sees that everything runs" "grep -q '2 containers, all running' ~/r1"
docker stop -t 0 registry >/dev/null; server-care check > ~/r2 2>&1; test_ "sees a stopped container" "grep -q 'container registry: exited' ~/r2"; docker start registry >/dev/null; sleep 2

echo "--- nothing happens without a yes"
V=$(docker_version)
sudo server-care update --plan > ~/u0 2>&1; echo no | sudo server-care update > ~/u1 2>&1
test_ "the plan names Docker and its effect" "grep -q '^   docker-ce ' ~/u0 && grep -q 'every container is down' ~/u0"
test_ "cancelled, same version" "grep -q 'nothing was changed' ~/u1 && [ '$V' = \"\$(docker_version)\" ]"

echo "--- update, while a container is still being started"
docker run -d --rm --name temporary valkey/valkey:9-alpine sleep 15 >/dev/null
echo yes | sudo server-care update > ~/u2 2>&1
test_ "waited for the temporary container" "sudo grep -q 'temporary container running: temporary' $L"
test_ "Docker was updated" "[ '$V' != \"\$(docker_version)\" ]"
test_ "every service came back" "sudo grep -q 'everything that ran before is running' $L"
test_ "ended with: fine" "sudo tail -1 $L | grep -q 'RESULT: fine'"
test_ "nothing left to update" "sudo server-care update | grep -q 'Nothing to update'"

echo "--- rollback"
sudo server-care rollback --plan > ~/b0 2>&1; test_ "the plan shows the old Docker" "grep -q -- '→ $V' ~/b0"
echo yes | sudo server-care rollback > ~/b1 2>&1
test_ "old Docker is back" "[ '$V' = \"\$(docker_version)\" ]"
test_ "it is on hold" "apt-mark showhold | grep -q docker-ce"
test_ "containers run" "[ \$(docker ps -q | wc -l) = 2 ]"
echo yes | sudo server-care rollback --unhold >/dev/null 2>&1; test_ "hold removed" "[ -z \"\$(apt-mark showhold)\" ]"

echo "--- stack: a version that does not start and damages the data"
echo yes | server-care stack demo > ~/s1 2>&1
test_ "noticed" "grep -q 'RESULT: went back' ~/s1"
test_ "old version in the file, and running" "grep -q 'demo:1.0.0   # first' $C && docker compose -f $C ps --format '{{.Image}} {{.State}}' | grep -q '1.0.0 running'"
test_ "the data is back" "data | grep -q one && ! data | grep -q BROKEN"
echo "--- stack: a good version"
newest 3.0.0; echo yes | server-care stack demo > ~/s2 2>&1
test_ "new version runs with the old data" "grep -q 'RESULT: fine' ~/s2 && data | grep -q three && data | grep -q one"

echo "--- a service that does not come back is reported"
docker run -d --rm --name temporary valkey/valkey:9-alpine sleep 8 >/dev/null; rm -f ~/messages.txt
O=$(sudo readlink $L)
( until [ "$(sudo readlink $L)" != "$O" ] && sudo grep -q 'before:' $L; do sleep 0.1; done; docker stop -t 0 registry >/dev/null ) &
echo yes | sudo server-care update > ~/e1 2>&1; wait
test_ "named in the log" "sudo grep -q 'container registry: exited' $L"
test_ "update after a rollback: every old package was found" "sudo bash -c 'cd \$(ls -d /var/lib/server-care/points/20* | tail -1) && [ ! -e missing.txt ] && ls debs/*.deb'"
test_ "ends with PROBLEM and a message" "sudo grep '^RESULT' $L | tail -1 | grep -q PROBLEM && grep -q 'ended with a problem' ~/messages.txt"
echo; ((F)) && echo "RESULT: something failed" || echo "RESULT: all passed"; exit $F

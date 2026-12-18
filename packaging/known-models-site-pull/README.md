# Known-model list site pull

Every Tightbeam release publishes `known-models-v1.json` as a release asset.
These files copy the latest release's asset to the web server's served file, so
`https://tightbeam.ing/known-models/v1.json` follows the latest release.

Install on the web server (Ubuntu with curl, jq, sha256sum), as root:

    install -D -m 0755 pull.sh /usr/local/libexec/tightbeam/known-models-site-pull.sh
    install -m 0644 known-models-site-pull.service known-models-site-pull.timer /etc/systemd/system/
    systemctl daemon-reload && systemctl enable --now known-models-site-pull.timer

The served directory `/var/www/tightbeam.ing/known-models/` must exist. The
URL, destination and owner are the variables at the top of `pull.sh`. A failed
pull (no asset yet, network error, bad JSON) logs one line to the journal and
leaves the served file as it was; the next timer run tries again.

# SoccerShots batch worker

The worker uses the existing model and control APIs and the host's instance role. It does not contain credentials or account-specific resource values.

Before installation, create `/etc/soccershots-s3-worker.env` on the host from `soccershots-s3-worker.env.example`. Fill in the bucket, region, input/result prefixes, loopback model/control API URLs, token **file paths**, and a scratch directory under the temporary NVMe mount. Put token values only in the existing protected token files; do not put token values in this environment file.

For the Mac, enter the instance connection and private bucket/prefix values in SoccerShots Settings. They are stored in local app preferences and are not compiled into the app or committed to Git.

Install the isolated worker with `sudo ./install_soccershots_worker.sh` from this directory. The installer requires the host's existing service account, role, model API, control API, AWS CLI, and scratch mount. It installs only `soccershots-s3-worker.service` and this worker; it does not change the shared model service or other applications.

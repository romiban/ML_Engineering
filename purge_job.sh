#!/bin/bash
# TAPS purge - replaces purge_job_1.sh / purge_job_2.sh / purge_job_3.sh (DB2)
# Usage: purge_job.sh <jobnumber>
# Connection comes from PGHOST/PGPORT/PGUSER (.bash_profile) and ~/.pgpass.
# Do NOT add -1 / --single-transaction: the procedures commit per batch.
#
# crontab:
# 00 17 * * MON-FRI . $HOME/.bash_profile; /home/dcitprg/purge_job.sh 1 >> $HOME/logs/purge_job_1.log 2>&1
# 00 17 * * MON-FRI . $HOME/.bash_profile; /home/dcitprg/purge_job.sh 2 >> $HOME/logs/purge_job_2.log 2>&1
# 00 11 * * SAT,SUN . $HOME/.bash_profile; /home/dcitprg/purge_job.sh 1 >> $HOME/logs/purge_job_1.log 2>&1
# 00 11 * * SAT,SUN . $HOME/.bash_profile; /home/dcitprg/purge_job.sh 2 >> $HOME/logs/purge_job_2.log 2>&1
# 00 11 * * SAT,SUN . $HOME/.bash_profile; /home/dcitprg/purge_job.sh 3 >> $HOME/logs/purge_job_3.log 2>&1

set -uo pipefail

JOB="${1:?usage: $0 <jobnumber>}"
[[ "$JOB" =~ ^[0-9]+$ ]] || { echo "job number must be an integer" >&2; exit 2; }

echo "$(date '+%F %T') purgejob(${JOB}) start"
psql -X -q -v ON_ERROR_STOP=1 -d taps -c "CALL taps.purgejob(${JOB})"
RC=$?
echo "$(date '+%F %T') purgejob(${JOB}) end rc=${RC}"
exit $RC

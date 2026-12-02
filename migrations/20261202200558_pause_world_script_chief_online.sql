-- World Script activity does not establish that a chief is connected to Platinum.
select cron.alter_job(job_id := jobid, active := false)
from cron.job
where jobname = 'pd-chief-online-points' and active;

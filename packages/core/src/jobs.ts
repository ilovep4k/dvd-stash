// The job queue the /queue route reports and the pipelines feed. Jobs are
// session state; the BACKLOG stays derived from disk elsewhere — a job list
// and a backlog are different truths and only one of them survives restart.

export interface Job {
  id: string;
  name: string;
  running: boolean;
  progress: number;      // 0..1
  message: string;
  failed?: boolean;
}

export class JobQueue {
  private jobs = new Map<string, Job>();
  private counter = 0;
  private cancelled = new Set<string>();
  private controllers = new Map<string, AbortController>();

  start(name: string): Job {
    const job: Job = { id: String(++this.counter), name, running: true,
                       progress: 0, message: '' };
    this.jobs.set(job.id, job);
    this.controllers.set(job.id, new AbortController());
    return job;
  }

  /** The job's abort signal — the pipeline's runner spawns children with it,
   *  so cancel() reaches the actual makemkvcon/ffmpeg process. */
  signal(id: string): AbortSignal | undefined { return this.controllers.get(id)?.signal; }

  update(id: string, progress: number, message: string) {
    const job = this.jobs.get(id);
    // A finished job stays finished: the killed child's last progress lines
    // race the cancel, and a write here would resurrect "43% — ripping" over
    // "cancelled".
    if (!job || !job.running) return;
    job.progress = Math.max(0, Math.min(1, progress));
    job.message = message;
  }

  finish(id: string, failed = false, message = '') {
    const job = this.jobs.get(id);
    if (!job) return;
    job.running = false;
    // The pipeline's own failure races the cancel too — the aborted child
    // exits non-zero and the catch calls finish() with its error. The user
    // pressed Stop; "cancelled" is the truth, not the exit code it caused.
    if (this.cancelled.has(id)) { job.failed = true; job.message = 'cancelled'; return; }
    job.failed = failed;
    if (message) job.message = message;
  }

  cancel(id: string) {
    this.cancelled.add(id);
    this.controllers.get(id)?.abort();   // kills the running child, if any
    this.finish(id, true, 'cancelled');
  }
  isCancelled(id: string) { return this.cancelled.has(id); }
  clearFinished() { for (const [id, j] of this.jobs) if (!j.running) this.jobs.delete(id); }
  list(): Job[] { return [...this.jobs.values()]; }
}

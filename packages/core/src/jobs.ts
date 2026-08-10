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

  start(name: string): Job {
    const job: Job = { id: String(++this.counter), name, running: true,
                       progress: 0, message: '' };
    this.jobs.set(job.id, job);
    return job;
  }

  update(id: string, progress: number, message: string) {
    const job = this.jobs.get(id);
    if (!job) return;
    job.progress = Math.max(0, Math.min(1, progress));
    job.message = message;
  }

  finish(id: string, failed = false, message = '') {
    const job = this.jobs.get(id);
    if (!job) return;
    job.running = false;
    job.failed = failed;
    if (message) job.message = message;
  }

  cancel(id: string) { this.cancelled.add(id); this.finish(id, true, 'cancelled'); }
  isCancelled(id: string) { return this.cancelled.has(id); }
  clearFinished() { for (const [id, j] of this.jobs) if (!j.running) this.jobs.delete(id); }
  list(): Job[] { return [...this.jobs.values()]; }
}

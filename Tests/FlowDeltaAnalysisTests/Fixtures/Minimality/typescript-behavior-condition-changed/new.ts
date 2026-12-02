export function admit(queue: Job[], job: Job, capacity: number): boolean {
  let admitted = false;
  if (queue.length <= capacity) {
    queue.push(job);
    admitted = true;
  }
  audit(job, admitted);
  return admitted;
}

function retry(task, attempts) {
  let attempt = 0;
  while (attempt <= attempts) {
    attempt += 1;
    task.run(attempt);
  }
  return attempt;
}

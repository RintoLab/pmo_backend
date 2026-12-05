// Offline worker: consult a controlled measurement, not the network or PMO.
import { readFile, writeFile } from 'node:fs/promises';

const [assignmentFile, observationsFile, reportFile] = process.argv.slice(2);
const job = JSON.parse(await readFile(assignmentFile, 'utf8'));
const observations = JSON.parse(await readFile(observationsFile, 'utf8'));
const match = observations.find(row =>
  row.question === job.question && row.subject === job.snapshot.subject &&
  row.statement === job.snapshot.statement && row.applies_to === job.snapshot.applies_to);
if (!match) throw new Error('No matching observation; no report submitted');
const { event_id, exploration_request_id, fact_id, revision_id } = job;
await writeFile(reportFile, JSON.stringify({
  event_id, exploration_request_id, fact_id, revision_id,
  evidence: `${match.source}: ${match.observation}`,
}), {flag: 'wx', mode: 0o600});

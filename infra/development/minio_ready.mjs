// Run on the private network, without credentials. No tools needed in MinIO.
import { setTimeout as delay } from 'node:timers/promises'

const deadline = performance.now() + 90_000

async function ready(path) {
  const remaining = Math.floor(deadline - performance.now())
  if (remaining <= 0) throw Error('health deadline exceeded')
  let response
  try {
    response = await fetch('http://minio:9000/minio/health/' + path, {
      redirect: 'manual',
      signal: AbortSignal.timeout(Math.min(remaining, 3000)),
    })
  } catch (error) {
    if (error.name === 'TimeoutError' ||
        ['ECONNREFUSED', 'EAI_AGAIN', 'ECONNRESET', 'ETIMEDOUT'].includes(error.cause?.code)) return false
    throw Error('health request failed')
  }
  await response.body?.cancel()
  if (response.status === 503) return false
  if (response.status !== 200) throw Error('unexpected health status: ' + response.status)
  return response.headers.get('x-minio-server-status')?.toLowerCase() !== 'offline'
}

try {
  while (!(await ready('ready') && await ready('cluster'))) await delay(1000)
  console.log('minio: ready and cluster 200, not offline')
} catch (error) {
  console.error('minio: not ready:', error.message)
  process.exitCode = 1
}

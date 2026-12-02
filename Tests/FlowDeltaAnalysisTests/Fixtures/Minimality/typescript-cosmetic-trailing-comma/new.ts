export function request(url: string, retries: number): Promise<Response> {
  const options = { method: "GET", retries: retries, }
  log("request", url,)
  return send(url, options,)
}

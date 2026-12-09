import { timingSafeEqual } from "node:crypto";

/** Compare an operations bearer token without exposing its value in logs/errors. */
export function hasValidBearerToken(authorization: string | undefined, expectedToken: string): boolean {
  if (!authorization || !expectedToken) return false;
  const match = /^Bearer ([A-Za-z0-9._~-]+)$/i.exec(authorization);
  if (!match) return false;

  const supplied = Buffer.from(match[1], "utf8");
  const expected = Buffer.from(expectedToken, "utf8");
  return supplied.length === expected.length && timingSafeEqual(supplied, expected);
}

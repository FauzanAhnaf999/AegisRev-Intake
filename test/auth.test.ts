import assert from "node:assert/strict";
import test from "node:test";
import { hasValidBearerToken } from "../src/auth.js";

const token = "demo-status-token-never-use-outside-local-tests-0123456789";

test("operations bearer authentication accepts only the configured token", () => {
  assert.equal(hasValidBearerToken(`Bearer ${token}`, token), true);
  assert.equal(hasValidBearerToken(`Bearer ${token}x`, token), false);
  assert.equal(hasValidBearerToken(`Basic ${token}`, token), false);
  assert.equal(hasValidBearerToken(undefined, token), false);
  assert.equal(hasValidBearerToken("Bearer", token), false);
});

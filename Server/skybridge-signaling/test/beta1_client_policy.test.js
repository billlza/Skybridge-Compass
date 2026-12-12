'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createBeta1ClientPolicy } = require('../lib/beta1_client_policy');

const tenant = 'test-id-1';
const policy = {
  tenant_id: tenant,
  public_signaling_enabled: true,
  min_supported_client_version: '1.0.0'
};

test('Beta 1 is disabled by default and wildcard or malformed lists fail at startup', () => {
  for (const missing of [undefined, '', '  ']) {
    const eligible = createBeta1ClientPolicy(missing, '1.0.0');
    assert.equal(eligible('0.1.0', tenant, policy), false);
    assert.equal(eligible('0.1.0-beta.1', tenant, policy), false);
  }
  for (const invalid of ['*', 'tenant,*', 'a,,b', 'a b', 'a\nb', 'a'.repeat(257)]) {
    assert.throws(() => createBeta1ClientPolicy(invalid, '1.0.0'), /invalid_signaling_beta1_tenants/);
  }
});

test('Beta 1 requires an exact tenant match, persisted public policy and the reviewed floors', () => {
  const eligible = createBeta1ClientPolicy('other, test-id-1', '1.0.0');
  assert.equal(eligible('0.1.0', tenant, policy), true);
  assert.equal(eligible('0.1.0-beta.1', tenant, policy), true);
  assert.equal(eligible('0.1.0', 'other', policy), false);
  assert.equal(eligible('0.1.0', tenant.toUpperCase(), { ...policy, tenant_id: tenant.toUpperCase() }), false);
  for (const client of ['0.1', '0.1.0.0', '0.1.0-beta.01', '0.1.0-beta.1-debug', '1.0.2', ['0.1.0']]) {
    assert.equal(eligible(client, tenant, policy), false);
  }
  for (const invalid of [
    null, undefined, { ...policy, synthetic: true }, { ...policy, public_signaling_enabled: false },
    { ...policy, tenant_id: undefined }, { ...policy, min_supported_client_version: undefined }
  ]) {
    assert.equal(eligible('0.1.0', tenant, invalid), false);
  }
  for (const floor of ['1.0.1', '2.0.0', '1.0.0.1', '1.0.0-beta', 'bad', '']) {
    assert.equal(eligible('0.1.0', tenant, { ...policy, min_supported_client_version: floor }), false);
    assert.equal(createBeta1ClientPolicy(tenant, floor)('0.1.0', tenant, policy), false);
  }
});

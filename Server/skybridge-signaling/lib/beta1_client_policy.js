'use strict';

// Version labels describe compatibility only. Both callers supply a tenant
// derived from an authenticated principal, never a client-selected tenant.
function createBeta1ClientPolicy(tenantList, globalFloor) {
  const tenants = new Set();
  if (tenantList && tenantList.trim()) {
    for (const entry of tenantList.split(',')) {
      const id = entry.trim();
      if (!/^[A-Za-z0-9._:-]{1,256}$/.test(id)) {
        throw new Error('invalid_signaling_beta1_tenants');
      }
      tenants.add(id);
    }
  }

  // A change to either documented 1.x baseline requires fresh review. The
  // server's unset 0.0.0 global floor still inherits the tenant's 1.0.0.
  return (clientVersion, tenantId, policy) =>
    (clientVersion === '0.1.0' || clientVersion === '0.1.0-beta.1') &&
    (globalFloor === '1.0.0' || globalFloor === '0.0.0') &&
    tenants.has(tenantId) &&
    policy?.tenant_id === tenantId &&
    policy.public_signaling_enabled === true &&
    !policy.synthetic &&
    policy.min_supported_client_version === '1.0.0';
}

module.exports = { createBeta1ClientPolicy };

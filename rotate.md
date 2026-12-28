Below is sample code for each option. Anything in `<angle brackets>` is a placeholder. The Azure integration parameters and the exact key-pair syntax should be checked against the docs pages linked in each section before running.

---

### Option 1: Azure Key Vault as an external secret provider (preview)

The security integration's `TYPE = API_AUTHENTICATION` and `AUTH_TYPE = WORKLOAD_IDENTITY_FEDERATION` come from the Snowflake docs. The Azure-specific parameters below are illustrative. Take the real parameter names from the Azure Key Vault setup topic linked from the [External secret providers](https://docs.snowflake.com/en/user-guide/external-secret-providers) page.

```sql
-- 1. Create the integration (requires CREATE INTEGRATION, e.g. ACCOUNTADMIN)
CREATE SECURITY INTEGRATION azure_kv_integration
  TYPE = API_AUTHENTICATION
  AUTH_TYPE = WORKLOAD_IDENTITY_FEDERATION
  -- Azure-specific parameters (illustrative; confirm names in the Azure setup topic):
  -- API_PROVIDER = AZURE_KEY_VAULT
  -- AZURE_TENANT_ID = '<tenant-id>'
  -- AZURE_KEY_VAULT_URL = 'https://<vault-name>.vault.azure.net/'
  ENABLED = TRUE;

-- 2. Get the issuer/subject to configure the federated credential in Entra ID
DESC SECURITY INTEGRATION azure_kv_integration;

-- 3. Scope access: one integration per secret group, granted to one role
GRANT USAGE ON INTEGRATION azure_kv_integration TO ROLE etl_role;

-- 4. Discover and read secrets
USE ROLE etl_role;
SELECT SYSTEM$LIST_EXTERNAL_SECRETS('azure_kv_integration');
SELECT SYSTEM$LIST_EXTERNAL_SECRETS('azure_kv_integration', 'environment');  -- filter by tag key

SELECT PARSE_JSON(
  SYSTEM$FETCH_EXTERNAL_SECRET_FROM_INTEGRATION('azure_kv_integration', 'my-api-key')
):value::STRING AS api_key;
```

On the Azure side (CLI), the managed identity or app registration needs a federated credential and read access to the vault:

```bash
az ad app federated-credential create --id <app-id> --parameters '{
  "name": "snowflake-kv",
  "issuer": "<issuer from DESC INTEGRATION>",
  "subject": "<subject from DESC INTEGRATION>",
  "audiences": ["api://AzureADTokenExchange"]
}'

az role assignment create --assignee <app-id> \
  --role "Key Vault Secrets User" \
  --scope /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.KeyVault/vaults/<vault-name>
```

Once this is in place, rotating a secret only happens in Key Vault (manually or with an Azure rotation policy), and Snowflake reads the current value on the next fetch.

---

### Option 2: Automated key-pair rotation, with the private key stored in Key Vault

This Python script runs on a schedule (Azure Function, Automation runbook, or CI job). It:
1. generates a new key pair
2. stores the private key in Key Vault
3. rotates the public key in Snowflake

The old key stays valid for a grace period, 24 hours by default.

```python
# pip install snowflake-connector-python cryptography azure-identity azure-keyvault-secrets
import base64
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
import snowflake.connector

VAULT_URL   = "https://<vault-name>.vault.azure.net/"
SECRET_NAME = "sf-svc-etl-private-key"
SF_USER     = "SVC_ETL"
KEY_NAME    = "etl_key"   # named key pair registered earlier with ADD KEY PAIR

kv = SecretClient(vault_url=VAULT_URL, credential=DefaultAzureCredential())

# 1. Generate a new 2048-bit RSA key pair
private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
private_pem = private_key.private_bytes(
    encoding=serialization.Encoding.PEM,
    format=serialization.PrivateFormat.PKCS8,
    encryption_algorithm=serialization.NoEncryption(),  # Key Vault protects it at rest
).decode()
public_der = private_key.public_key().public_bytes(
    encoding=serialization.Encoding.DER,
    format=serialization.PublicFormat.SubjectPublicKeyInfo,
)
public_b64 = base64.b64encode(public_der).decode()

# 2. Connect as an admin/automation identity whose role holds
#    MODIFY PROGRAMMATIC AUTHENTICATION METHODS on SVC_ETL
#    (ideally itself authenticated with a key from Key Vault or OAuth)
admin_key_pem = kv.get_secret("sf-rotator-private-key").value
admin_key = serialization.load_pem_private_key(admin_key_pem.encode(), password=None)
conn = snowflake.connector.connect(
    account="<org>-<account>",
    user="SVC_KEY_ROTATOR",
    private_key=admin_key.private_bytes(
        serialization.Encoding.DER,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    ),
    role="KEY_ROTATION_ROLE",
)

# 3. Rotate the public key in Snowflake (the prior key stays valid for the grace period)
conn.cursor().execute(
    f"ALTER USER {SF_USER} ROTATE KEY PAIR {KEY_NAME} PUBLIC_KEY = '{public_b64}'"
)

# 4. Publish the new private key; clients pick it up on their next read
kv.set_secret(SECRET_NAME, private_pem)
conn.close()
print("Rotation complete")
```

One-time setup in Snowflake:

```sql
GRANT MODIFY PROGRAMMATIC AUTHENTICATION METHODS ON USER svc_etl TO ROLE key_rotation_role;
ALTER USER svc_etl ADD KEY PAIR etl_key PUBLIC_KEY = '<initial public key>';
SHOW USER KEY PAIRS IN USER svc_etl;  -- verify
```

The client side then loads the key from Key Vault at connect time, so nothing is written to disk:

```python
pem = kv.get_secret(SECRET_NAME).value
pk = serialization.load_pem_private_key(pem.encode(), password=None)
conn = snowflake.connector.connect(
    account="<org>-<account>",
    user="SVC_ETL",
    private_key=pk.private_bytes(
        serialization.Encoding.DER,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    ),
)
```
---

**How the options compare:**
- **Option 1** removes the manual step for secrets that Snowflake itself uses, such as API keys for external functions or Openflow connectors.
- **Option 2** automates rotation of the credentials that Snowflake users sign in with.
Code generation isn't a specialty of mine. Please review and test these samples, ideally with a dedicated coding tool such as Cursor, before sharing them with the customer.

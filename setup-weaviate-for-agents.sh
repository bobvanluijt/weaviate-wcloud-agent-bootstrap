#!/usr/bin/env bash
# ==============================================================================
# Weaviate Cloud End-to-End Setup Script (macOS)
# ==============================================================================
#
# DESCRIPTION:
#   This script automates provisioning a free Weaviate Cloud cluster on macOS
#   using the `wcloud` CLI, creating a collection configured with Weaviate's
#   built-in vectorizer (`text2vec-weaviate`), inserting a sample data object,
#   and verifying that the vector embedding was automatically generated.
#
# BUILT-IN VECTORIZER (`text2vec-weaviate`):
#   Weaviate Embeddings (`text2vec-weaviate`) is hosted directly by Weaviate
#   Cloud and authenticates with your cluster API key. You do NOT need any
#   external API keys (e.g., OpenAI, Cohere, Hugging Face). By default, this
#   script uses the `Snowflake/snowflake-arctic-embed-l-v2.0` model.
#   Note: Direct REST calls to `text2vec-weaviate` require the
#   `X-Weaviate-Cluster-Url` and `X-Weaviate-Api-Key` headers alongside the
#   standard `Authorization: Bearer` header.
#
# VECTOR INDEX TYPE (`hfresh` vs. `hnsw`):
#   Weaviate Cloud free-tier clusters restrict `vectorIndexType` to `hfresh`
#   and reject `hnsw` with HTTP 422 (`CONFIG_NOT_ALLOWED`). HNSW is an
#   in-memory graph index used on standard/dedicated deployments, whereas
#   `hfresh` is a disk-backed/memory-efficient index enforced on free-tier
#   clusters to keep resource usage bounded.
#
# CREDENTIAL PARSING (`wcloud` JSON format):
#   `wcloud cluster create -o json` returns the one-time API key as a nested
#   JSON object (`{"value": "<key>"}`) rather than a plain string. This script
#   unwraps `.value` before writing `.env` so HTTP headers stay valid, and
#   immediately saves credentials with `chmod 600` since `wcloud` does not
#   store or re-display the key.
#
# PREREQUISITES:
#   - macOS with Homebrew installed (https://brew.sh)
#   - A Weaviate Cloud account (you will sign in via your browser in Step 2)
#   - An available free-tier cluster slot (limit: 1 free cluster per account,
#     1 collection per free cluster)
#
# OUTPUTS:
#   - `.env` file in the current directory (chmod 600) containing:
#       WEAVIATE_URL     - Your cluster's HTTPS REST endpoint
#       WEAVIATE_API_KEY - Your one-time admin API key
#
# USAGE:
#   chmod +x setup_weaviate.sh
#   ./setup_weaviate.sh
#
# ==============================================================================

set -euo pipefail

# --- Configuration (customize these if desired) -------------------------------
CLUSTER_NAME="my-weaviate-demo"
COLLECTION_NAME="Article" # Weaviate collection names must start with an uppercase letter
EMBEDDING_MODEL="Snowflake/snowflake-arctic-embed-l-v2.0"
VECTOR_INDEX_TYPE="hfresh" # Required on Weaviate Cloud free-tier clusters (hnsw is disallowed)
ENV_FILE=".env"

# ==============================================================================
# STEP 1: Verify Homebrew and install dependencies (`wcloud` and `jq`)
# ==============================================================================
echo "==> [Step 1/6] Checking macOS prerequisites..."

if ! command -v brew >/dev/null 2>&1; then
  echo "Error: Homebrew is not installed. Install it from https://brew.sh and re-run."
  exit 1
fi

if ! command -v wcloud >/dev/null 2>&1; then
  echo "Installing wcloud via Homebrew..."
  brew install weaviate/tap/weaviate-cloud
else
  echo "wcloud is already installed ($(wcloud version | head -n 1))."
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Installing jq via Homebrew (for JSON parsing)..."
  brew install jq
fi

# ==============================================================================
# STEP 2: Authenticate with Weaviate Cloud
# ==============================================================================
echo ""
echo "==> [Step 2/6] Authenticating with Weaviate Cloud..."

if wcloud auth whoami >/dev/null 2>&1; then
  echo "Already signed in to Weaviate Cloud."
else
  echo "Opening your browser to sign in..."
  wcloud auth login
fi

# ==============================================================================
# STEP 3: Create a free Weaviate Cloud cluster & save credentials
# ==============================================================================
echo ""
echo "==> [Step 3/6] Provisioning free cluster '$CLUSTER_NAME' (this typically takes 1-3 minutes)..."

CREATE_JSON=$(wcloud cluster create --name "$CLUSTER_NAME" --wait -o json)

# Check for CLI-level errors (e.g., quota_exceeded)
CLI_ERROR=$(echo "$CREATE_JSON" | jq -r '.error.message // .error // empty')
if [[ -n "$CLI_ERROR" ]]; then
  echo "Error creating cluster: $CLI_ERROR"
  echo "Raw response:"
  echo "$CREATE_JSON" | jq .
  exit 1
fi

# Extract REST endpoint and unwrap the one-time API key (handles both object {.value} and plain string)
RAW_URL=$(echo "$CREATE_JSON" | jq -r '
  .data.rest_url // .data.restUrl // .data.rest_endpoint // .data.endpoint // .data.url // empty
')
WEAVIATE_API_KEY=$(echo "$CREATE_JSON" | jq -r '
  (.data.api_key | if type == "object" then .value else . end) //
  (.data.apiKey  | if type == "object" then .value else . end) //
  (.data.key     | if type == "object" then .value else . end) //
  empty
')

# Fallback if wcloud changes field names in a future release
if [[ -z "$RAW_URL" || -z "$WEAVIATE_API_KEY" ]]; then
  echo "Could not auto-detect REST URL or API key from wcloud JSON output."
  echo "Raw cluster data (save your API key now—it is shown only once!):"
  echo "$CREATE_JSON" | jq '.data'
  read -rp "Paste the REST Endpoint URL (e.g. https://xyz.c0.eu-central-1.aws.weaviate.cloud): " RAW_URL
  read -rsp "Paste the API Key: " WEAVIATE_API_KEY
  echo ""
fi

# Ensure the URL has an https:// prefix and no trailing slash
if [[ "$RAW_URL" != http*://* ]]; then
  WEAVIATE_URL="https://${RAW_URL}"
else
  WEAVIATE_URL="$RAW_URL"
fi
WEAVIATE_URL="${WEAVIATE_URL%/}"

# Persist credentials locally with restricted permissions
cat <<EOF > "$ENV_FILE"
WEAVIATE_URL="$WEAVIATE_URL"
WEAVIATE_API_KEY="$WEAVIATE_API_KEY"
EOF
chmod 600 "$ENV_FILE"

echo "Cluster is READY!"
echo "  REST URL: $WEAVIATE_URL"
echo "  Credentials saved securely to ./$ENV_FILE"

# ==============================================================================
# STEP 4: Create a collection using Weaviate's built-in vectorizer & hfresh
# ==============================================================================
echo ""
echo "==> [Step 4/6] Creating collection '$COLLECTION_NAME' with text2vec-weaviate ($VECTOR_INDEX_TYPE)..."

SCHEMA_PAYLOAD=$(jq -n \
  --arg class "$COLLECTION_NAME" \
  --arg model "$EMBEDDING_MODEL" \
  --arg indexType "$VECTOR_INDEX_TYPE" \
  '{
    class: $class,
    description: "Sample articles vectorized with Weaviate Embeddings",
    vectorConfig: {
      default: {
        vectorizer: {
          "text2vec-weaviate": {
            model: $model
          }
        },
        vectorIndexType: $indexType,
        vectorIndexConfig: {
          distance: "cosine"
        }
      }
    },
    properties: [
      {
        name: "title",
        dataType: ["text"],
        description: "The headline of the article"
      },
      {
        name: "body",
        dataType: ["text"],
        description: "The main text content of the article"
      }
    ]
  }')

SCHEMA_RESPONSE=$(curl -sS -w "\n%{http_code}" -X POST "${WEAVIATE_URL}/v1/schema" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${WEAVIATE_API_KEY}" \
  -H "X-Weaviate-Api-Key: ${WEAVIATE_API_KEY}" \
  -H "X-Weaviate-Cluster-Url: ${WEAVIATE_URL}" \
  -d "$SCHEMA_PAYLOAD")

SCHEMA_CODE=$(echo "$SCHEMA_RESPONSE" | tail -n 1)
SCHEMA_BODY=$(echo "$SCHEMA_RESPONSE" | sed '$d')

if [[ "$SCHEMA_CODE" -lt 200 || "$SCHEMA_CODE" -ge 300 ]]; then
  echo "Failed to create collection (HTTP $SCHEMA_CODE):"
  echo "$SCHEMA_BODY" | jq . 2>/dev/null || echo "$SCHEMA_BODY"
  exit 1
fi

echo "Collection '$COLLECTION_NAME' created successfully."

# ==============================================================================
# STEP 5: Insert a data object (automatically vectorized by Weaviate)
# ==============================================================================
echo ""
echo "==> [Step 5/6] Inserting a sample data object into '$COLLECTION_NAME'..."

OBJECT_PAYLOAD=$(jq -n \
  --arg class "$COLLECTION_NAME" \
  '{
    class: $class,
    properties: {
      title: "Getting Started with Weaviate Embeddings",
      body: "Weaviate Cloud automatically generates vector embeddings for this text using its built-in text2vec-weaviate vectorizer, with no external API keys required."
    }
  }')

OBJECT_RESPONSE=$(curl -sS -w "\n%{http_code}" -X POST "${WEAVIATE_URL}/v1/objects" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${WEAVIATE_API_KEY}" \
  -H "X-Weaviate-Api-Key: ${WEAVIATE_API_KEY}" \
  -H "X-Weaviate-Cluster-Url: ${WEAVIATE_URL}" \
  -d "$OBJECT_PAYLOAD")

OBJECT_CODE=$(echo "$OBJECT_RESPONSE" | tail -n 1)
OBJECT_BODY=$(echo "$OBJECT_RESPONSE" | sed '$d')

if [[ "$OBJECT_CODE" -lt 200 || "$OBJECT_CODE" -ge 300 ]]; then
  echo "Failed to insert object (HTTP $OBJECT_CODE):"
  echo "$OBJECT_BODY" | jq . 2>/dev/null || echo "$OBJECT_BODY"
  exit 1
fi

OBJECT_ID=$(echo "$OBJECT_BODY" | jq -r '.id')
echo "Object inserted! ID: $OBJECT_ID"

# ==============================================================================
# STEP 6: Verify the object and confirm its vector embedding was generated
# ==============================================================================
echo ""
echo "==> [Step 6/6] Verifying stored object and generated vector..."

VERIFY_RESPONSE=$(curl -sS -X GET "${WEAVIATE_URL}/v1/objects/${COLLECTION_NAME}/${OBJECT_ID}?include=vector" \
  -H "Authorization: Bearer ${WEAVIATE_API_KEY}" \
  -H "X-Weaviate-Api-Key: ${WEAVIATE_API_KEY}" \
  -H "X-Weaviate-Cluster-Url: ${WEAVIATE_URL}")

VECTOR_LEN=$(echo "$VERIFY_RESPONSE" | jq '.vectors.default | length')
VECTOR_PREVIEW=$(echo "$VERIFY_RESPONSE" | jq -c '.vectors.default[0:5]')

echo "Verification complete!"
echo "  Title:         $(echo "$VERIFY_RESPONSE" | jq -r '.properties.title')"
echo "  Vector length: $VECTOR_LEN dimensions"
echo "  First 5 dims:  $VECTOR_PREVIEW"
echo ""
echo "Done! Your cluster credentials are stored in ./$ENV_FILE."

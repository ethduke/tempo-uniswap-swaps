#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<USAGE
Usage:
  $(basename "$0") --token-in <addr> --token-out <addr> --amount-in <raw-int>

Required env:
  PRIVATE_KEY
  UNISWAP_API_KEY

Optional env:
  RPC_URL=https://rpc.presto.tempo.xyz
  CHAIN_ID=4217
  SLIPPAGE_BPS=250   # 2.5%
USAGE
}

TOKEN_IN=""
TOKEN_OUT=""
AMOUNT_IN=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --token-in) TOKEN_IN="$2"; shift 2 ;;
    --token-out) TOKEN_OUT="$2"; shift 2 ;;
    --amount-in) AMOUNT_IN="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -z "$TOKEN_IN" || -z "$TOKEN_OUT" || -z "$AMOUNT_IN" ]]; then
  usage
  exit 1
fi

: "${PRIVATE_KEY:?PRIVATE_KEY is required}"
: "${UNISWAP_API_KEY:?UNISWAP_API_KEY is required}"

RPC_URL="${RPC_URL:-https://rpc.presto.tempo.xyz}"
CHAIN_ID="${CHAIN_ID:-4217}"
SLIPPAGE_BPS="${SLIPPAGE_BPS:-250}"
SLIPPAGE=$(awk "BEGIN { printf \"%.2f\", ${SLIPPAGE_BPS}/100 }")

WALLET=$(cast wallet address --private-key "$PRIVATE_KEY")
PERMIT2="0x000000000022D473030F116dDEE9F6B43aC78BA3"
MAX_UINT256="0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
MAX_UINT160="1461501637330902918203684832716283019655932542975"

echo "wallet=$WALLET chain=$CHAIN_ID amount_in=$AMOUNT_IN"

QUOTE_PAYLOAD=$(jq -cn \
  --arg type "EXACT_INPUT" \
  --arg amount "$AMOUNT_IN" \
  --argjson tokenInChainId "$CHAIN_ID" \
  --argjson tokenOutChainId "$CHAIN_ID" \
  --arg tokenIn "$TOKEN_IN" \
  --arg tokenOut "$TOKEN_OUT" \
  --arg swapper "$WALLET" \
  --argjson slippageTolerance "$SLIPPAGE" \
  '{type:$type,amount:$amount,tokenInChainId:$tokenInChainId,tokenOutChainId:$tokenOutChainId,tokenIn:$tokenIn,tokenOut:$tokenOut,swapper:$swapper,slippageTolerance:$slippageTolerance}')

QUOTE_RESP=$(curl -sS https://trade-api.gateway.uniswap.org/v1/quote \
  -H 'content-type: application/json' \
  -H "x-api-key: $UNISWAP_API_KEY" \
  --data "$QUOTE_PAYLOAD")

if [[ "$(echo "$QUOTE_RESP" | jq -r '.errorCode // empty')" != "" ]]; then
  echo "$QUOTE_RESP" | jq .
  exit 1
fi

QUOTE_JSON=$(echo "$QUOTE_RESP" | jq '.quote')
if [[ "$QUOTE_JSON" == "null" ]]; then
  echo "No quote returned"
  echo "$QUOTE_RESP" | jq .
  exit 1
fi

# Ensure token -> Permit2 approval exists.
ALLOW_TO_PERMIT2=$(cast call "$TOKEN_IN" "allowance(address,address)(uint256)" "$WALLET" "$PERMIT2" --rpc-url "$RPC_URL")
ALLOW_TO_PERMIT2=${ALLOW_TO_PERMIT2%% *}
if [[ "$ALLOW_TO_PERMIT2" == "0" ]]; then
  echo "Approving token to Permit2..."
  cast send "$TOKEN_IN" "approve(address,uint256)" "$PERMIT2" "$MAX_UINT256" \
    --private-key "$PRIVATE_KEY" --rpc-url "$RPC_URL" --gas-limit 900000 >/dev/null
fi

# Ensure Permit2 allowance to spender exists.
SPENDER=$(echo "$QUOTE_RESP" | jq -r '.permitData.values.spender // empty')
if [[ -n "$SPENDER" && "$SPENDER" != "null" ]]; then
  EXP=$(( $(date +%s) + 31536000 ))
  echo "Setting Permit2 allowance for spender=$SPENDER..."
  cast send "$PERMIT2" "approve(address,address,uint160,uint48)" \
    "$TOKEN_IN" "$SPENDER" "$MAX_UINT160" "$EXP" \
    --private-key "$PRIVATE_KEY" --rpc-url "$RPC_URL" --gas-limit 900000 >/dev/null
fi

SWAP_REQ=$(jq -cn --argjson q "$QUOTE_JSON" '{quote:$q}')
SWAP_RESP=$(curl -sS https://trade-api.gateway.uniswap.org/v1/swap \
  -H 'content-type: application/json' \
  -H "x-api-key: $UNISWAP_API_KEY" \
  --data "$SWAP_REQ")

if [[ "$(echo "$SWAP_RESP" | jq -r '.errorCode // empty')" != "" ]]; then
  echo "$SWAP_RESP" | jq .
  exit 1
fi

TO=$(echo "$SWAP_RESP" | jq -r '.swap.to')
DATA=$(echo "$SWAP_RESP" | jq -r '.swap.data')
GAS_LIMIT=$(echo "$SWAP_RESP" | jq -r '.swap.gasLimit')
MAX_FEE=$(echo "$SWAP_RESP" | jq -r '.swap.maxFeePerGas')

SIM=$(curl -sS "$RPC_URL" -H 'content-type: application/json' --data "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"eth_call\",\"params\":[{\"from\":\"$WALLET\",\"to\":\"$TO\",\"data\":\"$DATA\"},\"latest\"]}")
if echo "$SIM" | jq -e '.error' >/dev/null; then
  echo "Simulation failed"
  echo "$SIM" | jq .
  exit 1
fi

echo "Broadcasting swap tx..."
cast send "$TO" "$DATA" \
  --private-key "$PRIVATE_KEY" \
  --rpc-url "$RPC_URL" \
  --gas-limit "$GAS_LIMIT" \
  --gas-price "$MAX_FEE"

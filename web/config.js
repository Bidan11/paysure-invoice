// PaySure Invoice — web app configuration.
// Fill in after deploying PaySureInvoice (see contracts/script/DeployAevum.s.sol).
export const CONFIG = {
  // PaySureInvoice contract address (Aevum testnet once deployed; local anvil while developing).
  paysureAddress: "0x0000000000000000000000000000000000000000",
  // Guarded relayer for gasless payments (scripts/src/relayer.ts). Empty = gasless off.
  relayerUrl: "",
  // Aevum testnet RPC (read-only calls before a wallet connects).
  rpcUrl: "https://rpc-test.qday.info",
  chainId: 44005,
  explorer: "https://explorer-test.qday.info",
};

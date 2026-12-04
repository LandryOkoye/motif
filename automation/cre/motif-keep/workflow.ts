// motif-keep workflow logic: the Chainlink CRE workflow that keeps Motif vaults swept and checkpointed.
//
// On a cron schedule it asks MotifUpkeep.checkUpkeep whether each job (0 = sweep, 1 = checkpoint, 2 = fill
// queued cash redemptions) has work.
// When one does, the DON signs checkUpkeep's performData as a report and the CRE forwarder delivers it to
// MotifUpkeep.onReport, which re-checks every vault before acting. Reads use the last finalized block so
// every node sees the same state.
import {
  bytesToHex,
  cre,
  encodeCallMsg,
  EVMClient,
  getNetwork,
  LAST_FINALIZED_BLOCK_NUMBER,
  prepareReportRequest,
  TxStatus,
  type Runtime,
} from "@chainlink/cre-sdk";
import {
  decodeFunctionResult,
  encodeAbiParameters,
  encodeFunctionData,
  parseAbi,
  zeroAddress,
  type Address,
  type Hex,
} from "viem";
import { z } from "zod";

export const configSchema = z.object({
  chainSelectorName: z.string(),
  upkeepAddress: z.string(),
  schedule: z.string(),
  // checkUpkeep looks at motifs [0, maxMotifs); MotifUpkeep caps each batch at its own maxBatch.
  maxMotifs: z.number().int().positive(),
  writeGasLimit: z.string(),
});
export type Config = z.infer<typeof configSchema>;

export const UPKEEP_ABI = parseAbi(["function checkUpkeep(bytes checkData) view returns (bool upkeepNeeded, bytes performData)"]);
const JOBS = [
  { id: 0, name: "sweep" },
  { id: 1, name: "checkpoint" },
  { id: 2, name: "fill" },
] as const;

function evmClientFor(config: Config): EVMClient {
  const network = getNetwork({ chainFamily: "evm", chainSelectorName: config.chainSelectorName });
  if (!network) throw new Error(`network not found: ${config.chainSelectorName}`);
  return new EVMClient(network.chainSelector.selector);
}

function checkUpkeep(runtime: Runtime<Config>, evm: EVMClient, upkeep: Address, job: number): readonly [boolean, Hex] {
  const checkData = encodeAbiParameters(
    [{ type: "uint8" }, { type: "uint256" }, { type: "uint256" }],
    [job, 0n, BigInt(runtime.config.maxMotifs)],
  );
  const result = evm
    .callContract(runtime, {
      call: encodeCallMsg({
        from: zeroAddress,
        to: upkeep,
        data: encodeFunctionData({ abi: UPKEEP_ABI, functionName: "checkUpkeep", args: [checkData] }),
      }),
      blockNumber: LAST_FINALIZED_BLOCK_NUMBER,
    })
    .result();
  return decodeFunctionResult({ abi: UPKEEP_ABI, functionName: "checkUpkeep", data: bytesToHex(result.data) });
}

export const onCron = (runtime: Runtime<Config>): string => {
  const config = runtime.config;
  if (config.upkeepAddress.toLowerCase() === zeroAddress) {
    throw new Error("set upkeepAddress (deployments/84532.json contracts.MotifUpkeep)");
  }
  const upkeep = config.upkeepAddress as Address;
  const evm = evmClientFor(config);

  const done: string[] = [];
  for (const job of JOBS) {
    let needed: boolean;
    let performData: Hex;
    try {
      [needed, performData] = checkUpkeep(runtime, evm, upkeep, job.id);
    } catch (e) {
      // An upkeep deployed before this job existed reverts with UnknownJob; the other jobs still run.
      runtime.log(`${job.name}: check failed: ${e instanceof Error ? e.message : String(e)}`);
      continue;
    }
    if (!needed) {
      runtime.log(`${job.name}: nothing due`);
      continue;
    }
    const report = runtime.report(prepareReportRequest(performData)).result();
    const write = evm
      .writeReport(runtime, { receiver: upkeep, report, gasConfig: { gasLimit: config.writeGasLimit } })
      .result();
    if (write.txStatus !== TxStatus.SUCCESS) {
      throw new Error(`${job.name}: write failed: ${write.errorMessage || write.txStatus}`);
    }
    const tx = bytesToHex(write.txHash || new Uint8Array(32));
    runtime.log(`${job.name}: performed in ${tx}`);
    done.push(`${job.name}:${tx}`);
  }
  return done.length ? done.join(",") : "nothing due";
};

export function initWorkflow(config: Config) {
  return [cre.handler(new cre.capabilities.CronCapability().trigger({ schedule: config.schedule }), onCron)];
}


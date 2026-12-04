import { describe, expect } from "bun:test";
import { TxStatus } from "@chainlink/cre-sdk";
import { addContractMock, EvmMock, newTestRuntime, test } from "@chainlink/cre-sdk/test";
import { decodeAbiParameters, encodeAbiParameters, type Address, type Hex } from "viem";
import { onCron, UPKEEP_ABI } from "./workflow";

const BASE_SEPOLIA = 10344971235874465080n; // ethereum-testnet-sepolia-base-1
const UPKEEP = "0x41E113a003A43B876DF5B6bdA42B06BBD3F87Dad" as Address;
const VAULT = "0x00000000000000000000000000000000000000aa" as Address;

const config = {
  chainSelectorName: "ethereum-testnet-sepolia-base-1",
  upkeepAddress: UPKEEP,
  schedule: "0 */5 * * * *",
  maxMotifs: 100,
  writeGasLimit: "3000000",
};

const performData = (job: number): Hex =>
  encodeAbiParameters([{ type: "uint8" }, { type: "address[]" }], [job, [VAULT]]);

/// `due` lists the jobs checkUpkeep reports work for; returns the jobs written, in order.
function run(due: number[]) {
  const evm = EvmMock.testInstance(BASE_SEPOLIA);
  const upkeep = addContractMock(evm, { address: UPKEEP, abi: UPKEEP_ABI });
  const asked: number[] = [];
  upkeep.checkUpkeep = (checkData: unknown) => {
    const [job, offset, limit] = decodeAbiParameters(
      [{ type: "uint8" }, { type: "uint256" }, { type: "uint256" }],
      checkData as Hex,
    );
    expect(offset).toBe(0n);
    expect(limit).toBe(100n);
    asked.push(job);
    return due.includes(job) ? [true, performData(job)] : [false, "0x"];
  };
  let writes = 0;
  upkeep.writeReport = () => {
    writes++;
    // plain object; the mock accepts the JSON reply shape at runtime
    return { txStatus: TxStatus.SUCCESS, txHash: new Uint8Array(32).fill(writes) } as any;
  };
  const runtime = newTestRuntime();
  (runtime as any).config = config;
  return { result: onCron(runtime as any), asked, writes: () => writes };
}

describe("motif-keep", () => {
  test("checks every job and writes nothing when nothing is due", () => {
    const r = run([]);
    expect(r.asked).toEqual([0, 1, 2]);
    expect(r.writes()).toBe(0);
    expect(r.result).toBe("nothing due");
  });

  test("writes one report per due job", () => {
    const r = run([0, 1]);
    expect(r.writes()).toBe(2);
    expect(r.result).toStartWith("sweep:0x01");
    expect(r.result).toContain(",checkpoint:0x02");
  });

  test("writes only the job that is due", () => {
    const r = run([1]);
    expect(r.writes()).toBe(1);
    expect(r.result).toStartWith("checkpoint:");
  });

  test("fills queued cash redemptions", () => {
    const r = run([2]);
    expect(r.writes()).toBe(1);
    expect(r.result).toStartWith("fill:");
  });

  test("a job the upkeep doesn't know is skipped; the others still run", () => {
    const evm = EvmMock.testInstance(BASE_SEPOLIA);
    const upkeep = addContractMock(evm, { address: UPKEEP, abi: UPKEEP_ABI });
    upkeep.checkUpkeep = (checkData: unknown) => {
      const [job] = decodeAbiParameters([{ type: "uint8" }, { type: "uint256" }, { type: "uint256" }], checkData as Hex);
      if (job === 2) throw new Error("execution reverted: UnknownJob(2)");
      return job === 0 ? [true, performData(0)] : [false, "0x"];
    };
    upkeep.writeReport = () => ({ txStatus: TxStatus.SUCCESS, txHash: new Uint8Array(32).fill(1) }) as any;
    const runtime = newTestRuntime();
    (runtime as any).config = config;
    expect(onCron(runtime as any)).toBe("sweep:0x" + "01".repeat(32));
  });

  test("refuses to run before the upkeep address is configured", () => {
    const evm = EvmMock.testInstance(BASE_SEPOLIA);
    addContractMock(evm, { address: UPKEEP, abi: UPKEEP_ABI });
    const runtime = newTestRuntime();
    (runtime as any).config = { ...config, upkeepAddress: "0x0000000000000000000000000000000000000000" };
    expect(() => onCron(runtime as any)).toThrow("set upkeepAddress");
  });
});

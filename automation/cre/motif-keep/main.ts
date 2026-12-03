// motif-keep entry point: CRE runs this module (see workflow.yaml). The logic lives in workflow.ts.
import { Runner } from "@chainlink/cre-sdk";
import { configSchema, initWorkflow, type Config } from "./workflow";

export async function main() {
  const runner = await Runner.newRunner<Config>({ configSchema });
  await runner.run(initWorkflow);
}

main();

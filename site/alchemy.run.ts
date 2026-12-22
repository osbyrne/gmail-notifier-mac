import * as Cloudflare from "@alchemy.run/cloudflare";
import * as Alchemy from "alchemy";
import * as Effect from "effect/Effect";

export default Alchemy.Stack(
  "gmailnotifierformac",
  {
    providers: Cloudflare.providers(),
    state: process.env.GITHUB_ACTIONS ? Alchemy.localState() : Cloudflare.state(),
  },
  Effect.gen(function* () {
    const site = yield* Cloudflare.Worker("Site", {
      name: "gmailnotifierformac",
      workersDev: true,
      compatibility: { date: "2026-01-01" },
      assets: { directory: "./public" },
    });
    return { url: site.url };
  }),
);

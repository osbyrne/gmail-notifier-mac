import * as Cloudflare from "@alchemy.run/cloudflare";
import * as GitHub from "@alchemy.run/github";
import * as Alchemy from "alchemy";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";

const GITHUB_OWNER = "osbyrne";
const GITHUB_REPOSITORY = "gmail-notifier-mac";

export default Alchemy.Stack(
  "gmailnotifierformac-github",
  {
    providers: Layer.mergeAll(Cloudflare.providers(), GitHub.providers()),
    state: Cloudflare.state(),
  },
  Effect.gen(function* () {
    const { accountId } = yield* yield* Cloudflare.CloudflareEnvironment;
    const ciToken = yield* Cloudflare.ApiToken.AccountApiToken("CIToken", {
      name: "gmailnotifierformac-deploy",
      accountId,
      policies: [
        {
          effect: "allow",
          permissionGroups: ["Workers Scripts Write"],
          resources: {
            [`com.cloudflare.api.account.${accountId}`]: "*",
          },
        },
      ],
    });

    yield* GitHub.Secret("CloudflareApiToken", {
      owner: GITHUB_OWNER,
      repository: GITHUB_REPOSITORY,
      name: "CLOUDFLARE_API_TOKEN",
      value: ciToken.value,
    });

    yield* GitHub.Variable("CloudflareAccountId", {
      owner: GITHUB_OWNER,
      repository: GITHUB_REPOSITORY,
      name: "CLOUDFLARE_ACCOUNT_ID",
      value: accountId,
    });

    return {
      tokenId: ciToken.tokenId,
    };
  }),
);

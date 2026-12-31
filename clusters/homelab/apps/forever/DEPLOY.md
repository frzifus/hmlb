# Deploying Forever

Step-by-step bring-up for the `forever` namespace (this folder). Order matters; expect **roughly
1–2 hours end to end**, most of it the TrinityCore compile and the game-data extraction.

```
secrets → image build → game data extraction → servers (Flux) → first-boot DB import → players
```

## 0. Prerequisites

- A machine/node that can spare **~14 GB RAM and ~25 GB storage** for the image build (any node;
  the job floats), and **~12 GB** storage for the extracted game data.
- The **WoW Forever beta client, build 1.60.1.70450** — the "World of Warcraft" folder that holds
  `.build.info` and `Data/` (NOT a `_classic_beta_` subfolder). No other client build will work.
- `kubectl`, `sops` (age key already configured for the cluster, like the other secrets here).
- A ghcr.io token with **write:packages** (create under your account → Settings → Developer
  settings → Tokens). Base64 it: `echo -n "frzifus:ghp_xxx" | base64`.

## 1. Secrets

```sh
cd clusters/homelab/apps/forever
cp secrets.example.yaml secrets.yaml
# fill in:
#   MYSQL_ROOT_PASSWORD, DB_PASSWORD, SOAP_PASSWORD   (no ' or " in the passwords)
#   PUBLIC_ADDRESS                                    (players' clients connect here; see step 5)
#   REALM_NAME                                        (shown in the realm list / launcher)
sops -e -i secrets.yaml
```

Then make Flux apply it: in `kustomization.yaml` replace

```yaml
  - secrets.example.yaml
```

with

```yaml
  - secrets.yaml
```

(leave `secrets.example.yaml` out of the kustomization — it is the committed, readable template.)

## 2. Build the images (one time, ~30–60 min)

1. Pin the source: in `imagebuild-job.yaml` set

   ```yaml
   env:
     - name: FOREVER_REF
       value: "<commit-sha or tag of jibay442/forever_docker>"
   ```

2. Put your base64'd ghcr auth into the `ghcr-credentials` Secret in the same file
   (`.dockerconfigjson`). When happy, split the Secret out into a sops-encrypted file
   (e.g. `secret-ghcr-credentials.yaml`) like `cicd-builds` does, instead of keeping it inline.

3. From a machine that can reach the cluster (before Flux reconciles the namespace, or
   the placeholder secret / un-pinned ref will already be applied):

   ```sh
   kubectl apply -f clusters/homelab/apps/forever/namespace.yaml
   kubectl -n forever apply -f clusters/homelab/apps/forever/imagebuild-job.yaml
   ```

   Watch: `kubectl -n forever logs -f job/imagebuild -c buildah` (TrinityCore compile logs; the
   `gencerts` step runs after it and fills the `certs` PVC).
   Then: `kubectl -n forever logs -f job/webimagebuild` (fast).

   Rebuild later = `kubectl -n forever delete job imagebuild webimagebuild --ignore-not-found`
   and re-apply.

If you prefer, merge / let Flux reconcile only this job by commenting everything except
`namespace.yaml` + `imagebuild-job.yaml` in `kustomization.yaml` for the first reconciles.

## 3. Get the game client in (one time)

1. Copy the client folder into the `client` PVC. Two options:

   a) **From a machine with the files** (needs a PVC-accessible helper): mount the PVC where you
      have the data, e.g. on a node or via your usual RWX workflow. The folder must end up at
      the PVC root: `.build.info` directly at the top, `Data/` next to it.

   b) **From a pod on the cluster** (the PVC is RWO — one pod at a time):

   ```sh
   kubectl -n forever run client-drop --rm -it --restart=Never \
     --image=docker.io/library/alpine:3.25 \
     --overrides='{"spec":{"volumes":[{"name":"client","persistentVolumeClaim":{"claimName":"client"}}],"containers":[{"name":"client-drop","image":"docker.io/library/alpine:3.25","stdin":true,"tty":true,"volumeMounts":[{"name":"client","mountPath":"/mnt"}]}]}}'
   ```

      then, from outside, push the folder into the pod:

   ```sh
   kubectl -n forever cp "/path/to/World of Warcraft/." client-drop:/mnt/
   ```

2. Extract the game data (~10–30 min; mmaps with `EXTRACT_MMAPS=1` take much longer):

   ```sh
   # NOT needed on first run (worldserver doesn't exist yet) — required on re-runs:
   kubectl -n forever scale statefulset worldserver --replicas=0
   kubectl -n forever apply -f clusters/homelab/apps/forever/extractor-job.yaml
   kubectl -n forever logs -f job/extractor
   ```

   It ends with a `du -sh` listing of `dbc gt cameras maps vmaps`. Verify:
   `kubectl -n forever exec deploy/... ` — simplest is to re-run a scratch pod listing
   `data-worldserver-0` — the `GameObjectModels.dtree` under `vmaps/` must exist (the
   worldserver's entrypoint refuses to start without it).

## 4. Bring up the stack

```sh
# merge the PR / let Flux reconcile, then:
flux reconcile kustomization homelab-apps --with-source
kubectl -n forever get pods -w
```

First start sequence (all normal):

- `mysql` starts, the init script creates `auth/characters/world/hotfixes`.
- `worldserver` imports the **TDB + updates on first start → a few minutes** with heavy log
  output; it then creates the realm row (`REALM_ID 70`).
- `bnetserver` waits for `mysql` healthy, **waits for the realm row**, updates its address to
  `PUBLIC_ADDRESS`, then listens on 1119/8081.

After both are 1/1:

```sh
kubectl -n forever logs statefulset/worldserver --tail=50 | grep -i "realm\|error"
```

## 5. Networking

- The MetalLB services ride **192.168.5.111** (shared with azerothcore): **1119**, **8081** and
  **8086 → pod 8085** (game). 8085 is already taken on that IP by `azerothcore-world`.
- `PUBLIC_ADDRESS` **must** be `192.168.5.111:8086` (or a DNS name resolving to it) — TrinityCore
  realm addresses accept `ip:port`. If the Forever client refuses the port suffix at login, fall
  back to a dedicated MetalLB IP for the namespace: comment out the `loadBalancerIP` +
  `allow-shared-ip` annotations in `services.yaml`, get an IP from your pool, and use it plain
  (`8085` then works too).
- `bnet-statefulset.yaml` pins `trinity.actual.battle.net` via `hostAliases` → set that to the
  clusterIP of the `bnet` Service (`kubectl -n forever get svc bnet`) before the first apply;
  bnetserver refuses to start otherwise and also uses the name as its LoginREST host.
- The website is served through the Envoy Gateway at `forever.klimlive.de` (HTTPS terminates at
  the gateway, Let's Encrypt handled there). DNS/external-dns picks the hostname up from the
  HTTPRoute.

## 6. Website, accounts, launcher

- Sign-up: `https://forever.klimlive.de` (rate limited per IP). The website creates accounts via
  SOAP to the worldserver (`SOAP_USER`/`SOAP_PASSWORD` from `forever-secrets`; the account is
  created on first use).
- Players need: the 70450 client **and** the CA certificate (download
  `forever_root_ca.crt` from the website) imported into their system trust store, then log in once
  in the launcher. The launcher installers are published by the forever_docker GitHub workflow —
  set `LAUNCHER_REPO`/`LAUNCHER_*_URL` in `secrets.yaml` (keys are in `secrets.example.yaml`) and
  restart the website deployment. Never commit or distribute `certs/ca/forever_root_ca.key`.
- Console access for admin commands:
  `kubectl -n forever attach statefulset/worldserver -it` (`bnetaccount create ...` etc.).

## 7. Updating

- Server update: bump/refresh the pinned `FOREVER_REF`, re-run `imagebuild-job`, then
  `kubectl -n forever rollout restart statefulset/worldserver statefulset/bnetserver`
  (new SQL updates apply on start).
- New game client build: reinstall the client in the `client` PVC, re-run the extractor, set
  `CLIENT_BUILD` env on the worldserver/bnetserver StatefulSets (see `.env.example` of the repo),
  restart.

## Troubleshooting quick hits

| Symptom | Where to look |
|---|---|
| worldserver CrashLoop "dbc is missing" | data volume empty → run extractor (step 3) |
| bnetserver refuses to start: cannot resolve trinity.actual.battle.net | hostAliases clusterIP wrong/missing (step 5) |
| bnetserver CrashLoop: certificates missing | certs PVC empty → re-run the `gencerts` step of imagebuild job |
| client connects but realm list empty | `PUBLIC_ADDRESS` wrong / realm row was written before bnetserver updated it — check `SELECT * FROM auth.realmlist` and the bnetserver logs |
| login over REST fails (8081) | cert chain mismatch: client must trust `forever_root_ca.crt` |

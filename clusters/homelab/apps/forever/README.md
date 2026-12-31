# Forever — World of Warcraft Forever beta (client 1.60.1.70450) private server.
#
# Based on https://github.com/jibay442/forever_docker (TrinityCore `forever` branch in Docker).
# Separate namespace from azerothcore: different client build, different core, different databases.
#
# For the step-by-step bring-up guide, see DEPLOY.md in this folder.
#
# # Components
#
# - imagebuild-job.yaml      builds ghcr.io/frzifus/forever (game servers) and forever-web (website)
#                            and generates the certificates (scripts/gen-certs.sh) onto the certs PVC
# - database.yaml            MySQL 8.0 StatefulSet (auth/characters/world/hotfixes DBs, init container
#                            seeds them like forever_docker/docker/mysql-init/01-trinity.sh)
# - world-statefulset.yaml   worldserver StatefulSet: game traffic + SOAP for the website
# - bnet-statefulset.yaml    bnetserver StatefulSet: Battle.net TLS login (1119) + REST login API (8081)
# - extractor-job.yaml       one-shot extraction of the game data from the WoW client (client PVC)
# - services.yaml            MetalLB LoadBalancer services (raw TCP, NOT via the Envoy Gateway)
# - website.yaml             account sign-up website + HTTPRoute (forever.klimlive.de)
# - secrets.example.yaml     credentials template -> copy to secrets.yaml, fill, sops-encrypt
#
# # Bring-up order
#
#  1. secrets: cp secrets.example.yaml secrets.yaml, fill values, sops -e -i secrets.yaml,
#     replace secrets.example.yaml with secrets.yaml in kustomization.yaml.
#  2. kubectl apply -f imagebuild-job.yaml (both images + certs; ~30-60 min, needs ~14Gi RAM on a node)
#  3. drop the game client into the client PVC (see "Game files" below), run extractor-job.yaml
#     (stop/scale the worldserver first: both mount the same data-worldserver-0 volume, RWO)
#  4. flux reconciles / kubectl apply -k . — worldserver imports the DB on first start, then
#     bnetserver waits for the realm row and updates its address.
#  5. players: install client build 70450, import certs/ca/forever_root_ca.crt (download from the
#     website), use the launcher pointed at PUBLIC_ADDRESS.
#
# # Game files (the one thing the image does NOT contain)
#
# The Dockerfile compiles the servers and ships the Trinity DB (TDB), but all game data (dbc, maps,
# vmaps) must be extracted from YOUR OWN game client — the forever_docker repo ships no Blizzard
# assets. You need the "World of Warcraft" folder of the Forever beta, build 1.60.1.70450 (the one
# holding .build.info and Data/, not _classic_beta_). Put it into the `client` PVC, e.g.:
#
#   kubectl -n forever create configmap -h   (no)  — just use a pod with the PVC mounted:
#   kubectl -n forever run drop-client --rm -it --image=docker.io/library/alpine:3.25 \
#     --overrides='{"spec":{"containers":[{"name":"c","image":"docker.io/library/alpine:3.25","stdin":true,"tty":true,"volumeMounts":[{"name":"c","mountPath":"/mnt"}]}],"volumes":[{"name":"c","persistentVolumeClaim":{"claimName":"client"}}]}}'
#   ...then copy the client folder into /mnt from the node holding it (or mount the PVC on a
#   machine that has the files). .build.info must sit at the PVC root, Data/ next to it.
#
# Then: kubectl -n forever delete job extractor --ignore-not-found && kubectl apply -f extractor-job.yaml
#
# # Ports on the shared MetalLB IP (192.168.5.111, like azerothcore)
#
# | external | pod  | service    |
# |----------|------|------------|
# | 1119     | 1119 | bnet login (TLS)     |
# | 8081     | 8081 | bnet login REST API  |
# | 8086     | 8085 | game (8085 is taken on the shared IP by azerothcore-world) |
#
# The website is HTTPS on forever.klimlive.de through the Envoy Gateway. MySQL (3306) and SOAP
# (7878) stay cluster-internal.

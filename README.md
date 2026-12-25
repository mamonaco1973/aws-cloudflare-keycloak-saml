# Cloudflare Access with a Private Keycloak: SAML Works, OIDC Does Not

Cloudflare Access can sign users in through an identity provider that the
internet cannot reach at all, but only over **SAML**. This lab shows it
with one private Keycloak, one AD user and two sites:

| Site | Access login | Result |
|---|---|---|
| `aws-saml.<zone>` | SAML | signs in, shows the page |
| `aws-oidc.<zone>` | OpenID Connect | Keycloak signs in, then Cloudflare fails at its callback |

Same browser, same Keycloak, same user. What differs is **who talks to
Keycloak**:

- **SAML is front channel only.** Keycloak gives the signed assertion to
  the *browser*, which posts it to
  `https://<team>.cloudflareaccess.com/cdn-cgi/access/callback`.
  Cloudflare checks the signature against the certificate it was given at
  setup and never calls Keycloak.
- **OIDC needs a back channel.** The browser brings back only an
  authorization code. Cloudflare's own servers must then call Keycloak's
  token endpoint to exchange the code for tokens. Keycloak's name
  resolves to a `10.x` address, so they cannot reach it.

## What it builds

```
                       internet
   +----------------------------------------------------+
   |  Cloudflare edge + Access (team domain, callback)  |
   +----------------------------------------------------+
            ^  tunnel (cloudflared dials out)       ^
            |                                       |  browser carries the
            |                                       |  SAML assertion or
   +--------|---------------- VPC (private) --------|-------------------+
   |        |                                       |                   |
   |  cloudflared ---> internal ALB :443 <---- Windows client (Edge)    |
   |  (2 routes:        |  aws-saml / aws-oidc -> Apache                |
   |   the sites only)  |  keycloak-private     -> Keycloak --LDAPS--> AD DC
   |                                                                    |
   |  NAT gateway: the only way out. Nothing comes in but the tunnel.   |
   +--------------------------------------------------------------------+
```

**01-directory**
- VPC with private subnets only (the NAT gateway sits in a public subnet
  by itself)
- mini-AD: a Samba 4 domain controller with users jsmith, edavis, rpatel
  and akumar. jsmith and edavis are in the AD group `apache-users`.
- the AD passwords, in Secrets Manager

**02-servers**
- **Keycloak 26**, federated to AD over LDAPS, with two clients for
  Cloudflare: an OIDC client and a SAML client. The SAML client signs
  responses and assertions with a key pair Terraform made.
- **One internal ALB** with one ACM certificate for all three names. By
  host name it serves Keycloak (`keycloak-private.<zone>`) and both sites
  (Apache). Keycloak's name is a **DNS-only** record in the same Cloudflare
  zone: a CNAME to the internal ALB, so public DNS answers with private
  `10.x` addresses and nothing on the internet can connect.
- **Windows Server 2025 client**, joined to the domain. It has no public IP
  and no inbound rule; you reach it with Session Manager. Edge's first-run
  prompts are off, and the favorites bar holds both sites and Keycloak.
- **cloudflared** in Docker on its own instance, with its token kept in SSM
  Parameter Store. The tunnel has routes for the two site names only, and
  **no private-network (WARP) routes**, so Cloudflare has no path to
  Keycloak.
- **Two Access logins** to the same Keycloak:
  - a generic SAML login: SSO URL, entity ID and the pinned signing
    certificate
  - a generic OIDC login: auth, token and certs URLs
- **One Access application per site**, each with a single login and a
  policy that admits the AD group `apache-users`

## Prerequisites

- AWS credentials (us-east-1)
- A domain on **Cloudflare** (`CF_ZONE` in `lab.env`) that public DNS
  delegates to Cloudflare, with **Zero Trust** set up once in the
  dashboard (a team name and the Free plan). The lab's three names and
  ACM's validation records all go in this zone.
- `CLOUDFLARE_API_TOKEN` exported, with these permissions:
  - Zone > DNS > Edit
  - Account > Cloudflare Tunnel > Edit
  - Account > Access: Apps and Policies > Edit
  - Account > Access: Organizations, Identity Providers, and Groups > Edit
- `aws`, `terraform`, `jq`, `curl`, `dig`
- For the Windows desktop: the AWS console (Fleet Manager), or the
  Session Manager plugin for the AWS CLI

`./check_env.sh` checks all of this.

## Build

```bash
export CLOUDFLARE_API_TOKEN=...
./apply.sh
```

The build takes about **12–20 minutes** (about 12 on the test run):

- The domain controller provisions Samba and reboots.
- Keycloak bootstraps.
- Windows joins the domain and reboots.

`apply.sh` waits for each of these, then runs `validate.sh`.

## Validate

`./validate.sh` runs the sign-ins inside the VPC, on the Keycloak host
through SSM Run Command. That's where a browser would have to be.
`signin.py` follows every redirect and form the way a browser does:

```
SAML jsmith  site -> Access -> Keycloak login -> signed assertion POSTed by
             the browser to Access -> site page                    PASS
SAML rpatel  Keycloak signs him in; Access refuses (not in apache-users)
OIDC jsmith  site -> Access -> Keycloak login -> code to Access's callback
             -> Cloudflare cannot reach the token URL -> error     PASS
```

It also checks the following:

- Keycloak's name resolves to `10.x` and can't be reached from the
  internet.
- The Windows client can reach Keycloak.
- The tunnel has only the two site routes.
- Both Access logins point at the private Keycloak.

It ends by printing Cloudflare's error page from the OIDC callback.

## Try it yourself

1. Get a password: `./get_password.sh jsmith`.
2. Open the Windows client:
   - In the console: Systems Manager > Fleet Manager > `cf-kc-windows` >
     Node actions > Connect with Remote Desktop. Sign in as
     `MCLOUD\jsmith`.
   - Or with a port forward:

     ```bash
     aws ssm start-session --target <windows instance id> \
       --document-name AWS-StartPortForwardingSession \
       --parameters portNumber=3389,localPortNumber=13389
     ```

     Then RDP to `localhost:13389`.
3. In Edge, open **aws-saml (SAML)** from the favorites bar and sign in to
   Keycloak with the same AD account. The page shows you, the `saml` login
   and your AD groups.
4. Open **aws-oidc (OIDC)**. Keycloak already has your session, so it sends
   you straight back to Cloudflare, which fails at the callback.

From any machine outside the VPC, `aws-saml` sends you to Keycloak's login
page, and the browser cannot load it. A private IdP only works for users
who are on the private network.

## Cost

About **$0.24/hour** while it runs (us-east-1 on-demand):

| Item | $/hour |
|---|---|
| Windows client, t3.medium (Windows) | 0.060 |
| NAT gateway + its public IPv4 | 0.050 |
| Keycloak, t3.medium | 0.042 |
| Internal ALB (+ minimal LCU) | 0.030 |
| Domain controller, t3.small | 0.021 |
| Apache + connector, 2 x t3.micro | 0.021 |
| EBS (about 90 GB gp3), Secrets Manager | 0.015 |

Cloudflare Tunnel, Access (Free plan, up to 50 users), DNS and the ACM
certificate add nothing.

## Teardown

```bash
./destroy.sh
```

Destroys 02-servers, then 01-directory. If Cloudflare still sees the
connector's connections, it retries the tunnel delete. It then searches AWS
(by the `lab` tag and by name) and Cloudflare for anything left and fails
if it finds any. Secrets are created with no recovery window, so their
names are free at once. The Cloudflare zone, its other records and the
Zero Trust organization are never touched.

## Files

| Path | What |
|---|---|
| `lab.env` | the Cloudflare zone and Keycloak's host name |
| `apply.sh`, `destroy.sh`, `check_env.sh`, `validate.sh` | build, teardown, prerequisites, checks |
| `signin.py` | the in-VPC browser stand-in validate.sh runs over SSM |
| `ssm.sh` | SSM Run Command helper |
| `get_password.sh` | prints lab passwords from Secrets Manager |
| `01-directory/` | VPC, NAT, mini-AD, AD secrets |
| `02-servers/` | Keycloak, ALB, certificates, Apache, Windows, connector, tunnel, Access |

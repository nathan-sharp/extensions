# Enterprise Resource Planning (ERP) Evaluation Guide

This guide deploys Odoo 20.0 and ERPNext v16 concurrently on a Raspberry Pi or a Windows PC for Local Area Network (LAN) testing.

## Quick Start (One Command)

Start Docker Desktop first on Windows, then run one command inside `ERP Software Eval`. Both scripts set `DOCKER_PLATFORM` automatically (`linux/amd64` on `x86_64` Windows, `linux/arm64` on 64-bit Raspberry Pi) and print the Uniform Resource Locator (URL) and credentials.

| Action | Windows PowerShell | Raspberry Pi Bash |
| :--- | :--- | :--- |
| Start Odoo 20.0 (`odoo_demo`, Transmission Control Protocol (TCP) port `8069`) | `.\setup.ps1 odoo` | `bash setup.sh odoo` |
| Start ERPNext v16 (`frontend`, TCP port `8081`) | `.\setup.ps1 erpnext` | `bash setup.sh erpnext` |
| Start ERPNext v16 first, then Odoo 20.0 | `.\setup.ps1 both` | `bash setup.sh both` |
| Show container status | `.\setup.ps1 status` | `bash setup.sh status` |
| Stop containers while preserving volumes | `.\setup.ps1 stop` | `bash setup.sh stop` |
| Stop containers and delete test volumes | `.\setup.ps1 reset` | `bash setup.sh reset` |

## Remote Device Clone and Run (One Command)

Commit and push `ERP Software Eval` to `origin/main` before running these commands on a remote device. Replace `both` with `odoo` or `erpnext` to run a single stack.

### Raspberry Pi or Linux (Bash)

```bash
git clone --depth 1 --branch main https://github.com/nathan-sharp/extensions.git && cd "extensions/ERP Software Eval" && bash setup.sh both
```

### Windows (PowerShell 5.1+)

```powershell
git clone --depth 1 --branch main https://github.com/nathan-sharp/extensions.git; if ($LASTEXITCODE -eq 0) { Set-Location "extensions\ERP Software Eval"; .\setup.ps1 both }
```

## Startup Instructions

### Windows (PowerShell)

1. Open Docker Desktop on Windows.
2. Wait until Docker Desktop displays `Engine running`.
3. Open PowerShell inside the `ERP Software Eval` directory.
4. Run `.\setup.ps1 odoo`, `.\setup.ps1 erpnext`, or `.\setup.ps1 both`.
5. Open the printed URL in a browser and sign in using the printed credentials.
6. Run `.\setup.ps1 stop` to stop containers or `.\setup.ps1 reset` to delete test volumes.

### Raspberry Pi (64-bit Linux Bash)

1. Verify a 64-bit Operating System (OS) (`uname -m` outputs `aarch64`) and Docker Compose v2 (`docker compose version`).
2. Configure 2048 mebibytes (MiB) of host swap on a 4096 MiB Raspberry Pi.
3. Open a terminal inside the `ERP Software Eval` directory.
4. Run `bash setup.sh odoo`, `bash setup.sh erpnext`, or `bash setup.sh both`.
5. Open the printed URL in a browser and sign in using the printed credentials.
6. Run `bash setup.sh stop` to stop containers or `bash setup.sh reset` to delete test volumes.

## Prerequisites and Assumptions

- **Hardware:** Raspberry Pi 4 or 5 with 4096 mebibytes (MiB) (4 gibibytes (GiB)) of Random Access Memory (RAM) and 32 GiB minimum storage.
- **Operating System (OS):** 64-bit Advanced RISC Machine (`linux/arm64` / `aarch64`) Linux OS.
- **Required Tools:** Docker Engine and Docker Compose Command-Line Interface (CLI) v2.
- **Swap Requirement:** Configure 2048 MiB of host swap space before starting containers.
- **Network Scope:** Both stacks bind to `0.0.0.0` on Transmission Control Protocol (TCP) ports `8069` (Odoo) and `8081` (ERPNext).

## Security and Supply Chain Warnings

> [!WARNING]
> Both stacks serve unencrypted Hypertext Transfer Protocol (HTTP) traffic on your LAN. Do not expose TCP ports `8069` or `8081` to the public internet without a Transport Layer Security (TLS) reverse proxy.

> [!CAUTION]
> Verify the existence, official publisher status, and security posture of all five container images on Docker Hub before pulling them: `odoo:20.0`, `postgres:16-alpine`, `frappe/erpnext:v16`, `mariadb:11.8`, and `redis:7-alpine`.

- Keep `.env` files private on the Raspberry Pi.
- Never commit `.env` files to Git.
- Database and Redis services expose zero host ports and communicate only over isolated Docker bridge networks.

## Memory Budget Calculation

Each container enforces a hard `mem_limit` to prevent Out-Of-Memory (OOM) kernel kills during concurrent evaluation on 4096 MiB RAM.

| Stack | Service | Memory Limit (MiB) | Phase |
| :--- | :--- | :---: | :--- |
| Odoo 20.0 | `db` (`postgres:16-alpine`) | 384 | Steady-state |
| Odoo 20.0 | `odoo` (`odoo:20.0`) | 768 | Steady-state |
| **Odoo Subtotal** | — | **1152** | **Steady-state** |
| ERPNext v16 | `db` (`mariadb:11.8`) | 512 | Steady-state |
| ERPNext v16 | `redis-cache` (`redis:7-alpine`) | 96 | Steady-state |
| ERPNext v16 | `redis-queue` (`redis:7-alpine`) | 96 | Steady-state |
| ERPNext v16 | `backend` (`frappe/erpnext:v16`) | 512 | Steady-state |
| ERPNext v16 | `frontend` (`frappe/erpnext:v16`) | 128 | Steady-state |
| ERPNext v16 | `websocket` (`frappe/erpnext:v16`) | 128 | Steady-state |
| ERPNext v16 | `queue-worker` (`frappe/erpnext:v16`) | 384 | Steady-state |
| ERPNext v16 | `scheduler` (`frappe/erpnext:v16`) | 192 | Steady-state |
| **ERPNext Subtotal** | — | **2048** | **Steady-state** |
| **Combined Stacks** | — | **3200** | **Steady-state** |
| **Raspberry Pi OS + Docker** | — | **400** | **Baseline** |
| **Total Steady-State** | — | **3600** | **496 MiB headroom** |

- One-shot initialization containers (`configurator` at 256 MiB and `create-site` at 1024 MiB) exit after provisioning completes.
- Start ERPNext before Odoo so `create-site` completes without competing for RAM.

## Manual Deployment Procedure (Without Setup Scripts)

1. Verify a 64-bit OS (`uname -m` outputs `aarch64`) and Docker Compose v2 (`docker compose version`).
2. Configure 2048 MiB of host swap on the Raspberry Pi.
3. Copy `Odoo/.env.example` to `Odoo/.env` and set a 16-character minimum random `POSTGRES_PASSWORD`.
4. Copy `ERPNext/.env.example` to `ERPNext/.env` and set 16-character minimum random passwords.
5. Run `docker compose up -d` inside the `ERPNext` directory.
6. Monitor `docker compose logs -f create-site` until `create-site` exits with code `0`.
7. Run `docker compose up -d` inside the `Odoo` directory.
8. Open `http://<raspberry-pi-ip>:8081` in a browser and sign in to ERPNext as `Administrator`.
9. Open `http://<raspberry-pi-ip>:8069` in a browser and create an Odoo test database.
10. Monitor real-time container RAM usage with `docker stats`.
11. Run `docker compose down -v` inside each stack directory to stop containers and delete test volumes.

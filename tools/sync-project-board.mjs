#!/usr/bin/env node
/**
 * Idempotently creates and synchronizes the ORNL GitHub Projects v2 Kanban board
 * ("OSCAR Platform Roadmap & Release Tracker") with Incorporated (v3.10-v3.11.15),
 * In Review / Draft PR (v3.12.0), and Planned (v3.12.0) items across ORNL/*.
 *
 * Prerequisite (one-time token scope grant):
 *   gh auth refresh -h github.com -s project,read:project
 *
 * Usage:
 *   node tools/sync-project-board.mjs [--dry-run]
 */

import { execFileSync } from 'node:child_process';

const ORG_LOGIN = 'ORNL';
const PROJECT_TITLE = 'OSCAR Platform Roadmap & Release Tracker';
const DRY_RUN = process.argv.includes('--dry-run');

const BOARD_ITEMS = [
    // Incorporated (v3.10.0 - v3.11.15)
    { repo: 'ORNL/oscar', kind: 'issue', number: 78, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 79, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 73, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 49, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 10, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 20, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 58, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 60, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 61, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 51, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 52, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 33, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 11, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 83, targetColumn: 'Done' },

    // Incorporated (v3.12.0 — Option A Split-at-Export, 10-Year Scale, Mobile Detectors, Custom Dashboards & Field Cutover)
    { repo: 'ORNL/osh-core', kind: 'pr', number: 11, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 22, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 64, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 53, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 54, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 12, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 34, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 88, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 80, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 81, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 57, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 49, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 76, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 50, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 84, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'issue', number: 19, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'issue', number: 21, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'issue', number: 63, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 77, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 75, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 74, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'issue', number: 52, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'issue', number: 46, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'issue', number: 49, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'issue', number: 41, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'issue', number: 44, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 87, targetColumn: 'Done' },

    // Incorporated (v3.12.1 — Staging CI Workflow, Sandbox TTL Auto-Shutdown & Printable Technician Handover One-Sheet PDF)
    { repo: 'ORNL/oscar', kind: 'pr', number: 89, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 90, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 91, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 92, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 55, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 65, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 35, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 36, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 93, targetColumn: 'Done' },

    // Incorporated (v3.12.2 — 10-Year Scale Hardening, Tiered Storage-Pressure Policies, WSL 2 sparseVhd & Non-Admin Staging Isolation)
    { repo: 'ORNL/osh-core', kind: 'pr', number: 12, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 23, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 24, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 25, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 26, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 66, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 67, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 68, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 56, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 57, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 37, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 94, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 95, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 96, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 97, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 98, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 99, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 100, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 104, targetColumn: 'Done' },

    // Incorporated (v4.0.0 Beignet — 2031+ Platform Foundation, JDK 25 LTS, PG 19 + PostGIS 3.7, Dual-LTS Ubuntu 24.04/26.04, Next.js 16 SWC, 0.00 MiB Spills, Live-Only dailyFile & 1-Click Passkey Cert Download)
    { repo: 'ORNL/oscar', kind: 'issue', number: 101, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 102, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 103, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 13, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 27, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 28, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 29, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 69, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 71, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 58, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 13, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 39, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 40, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 41, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 105, targetColumn: 'Done' },

    // Incorporated (v4.0.1 Beignet & Federation Hub v4.0.3 — Headscale/WireGuard/Caddy/Authentik ZTNA, Browser Hub Control Center, Bulk CSV Invites, Breaking-Change Guard, Offline Passkeys, Android 11-17 UX, Win PS 5.1 Fix & Guides #34-#35)
    { repo: 'ORNL/oscar', kind: 'pr', number: 106, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 107, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 108, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 109, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 110, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 72, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 73, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 74, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 59, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 60, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 61, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 62, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 63, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 14, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 15, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 16, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 42, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 4, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 9, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 10, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 11, targetColumn: 'Done' },

    // Incorporated (v4.0.2 Beignet & Federation Hub v4.0.4-v4.0.6 — Security Hardening, Ed25519 Updates, v3-WP OCR, RS-350, Win PS 5.1 & Native Gradle)
    { repo: 'ORNL/oscar', kind: 'pr', number: 111, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 112, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 113, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 114, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 115, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 14, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 30, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 31, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 75, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 76, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 77, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 64, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 43, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 44, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 45, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 46, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 12, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 13, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 14, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 15, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 16, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 17, targetColumn: 'Done' },

    // Incorporated (v4.0.3 Beignet — Sparse RAW_TELEMETRY Stream Sets, O(1)/O(log N) Cold Latest, Gateway EML Upload, Sandbox HSTS TLS, cross-spawn CVE & Community PRs #117-#120)
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 32, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 65, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 67, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 68, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 79, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 47, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 116, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 117, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 118, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 119, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 120, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 121, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 80, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 122, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 123, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 124, targetColumn: 'Done' },

    // Incorporated (v4.1.0 — Predictive Subsystem Health, 4-Tab /health, Operator UX Polish, Two-Layer SPIs, Bounded Backfill, Host Health Agent & 37 Video Guides)
    { repo: 'ORNL/oscar', kind: 'issue', number: 146, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 87, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 90, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 91, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 92, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 93, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 94, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 95, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 76, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 78, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 80, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 81, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 82, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 53, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 59, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 60, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 61, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 18, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 154, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 163, targetColumn: 'Done' },

    // Incorporated (v4.2.0 Ramen — Operational Analytics, Operator Oversight, Post-Maintenance Verification, Fleet Benchmarking, Visual 20-Rule Editor & Zero-SSH Host Admin)
    { repo: 'ORNL/oscar', kind: 'issue', number: 159, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 160, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 161, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 162, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 177, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 178, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 41, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 106, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 107, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 108, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 109, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 110, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 111, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 112, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 113, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 114, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 101, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 102, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 103, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 104, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 105, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 106, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 107, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 79, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 80, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 81, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 82, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 83, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 84, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 85, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 86, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 87, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 179, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 180, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 181, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 182, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 183, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 184, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 185, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 186, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 188, targetColumn: 'Done' },

    // Incorporated (v4.3.0 Ramen — Multi-Tenant OSCAR Academy, Shared :8444 Presence, OverflowTabs, 4-Locale Diagnostic Rules & Pagination-Scope Hardening)
    { repo: 'ORNL/oscar', kind: 'issue', number: 187, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 42, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 115, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 116, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 117, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 108, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 109, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 18, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 88, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 89, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 90, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 189, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 190, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 197, targetColumn: 'Done' },

    // Incorporated (v4.3.0 Ramen — Milestone #14: Long-Term Institutional Maintainability, Mechanical CI Guards, Safe Decomposition & 11-Language Global Support)
    { repo: 'ORNL/oscar', kind: 'issue', number: 193, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 194, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 191, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 195, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 192, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 196, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 198, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 209, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 43, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 15, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 16, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 118, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 127, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 128, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 129, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 110, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 111, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 112, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 113, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 114, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 115, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 19, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 23, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 199, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 210, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 215, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 216, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 217, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 18, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 19, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 44, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 130, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 131, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 132, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 116, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 117, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 94, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 95, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 96, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 20, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 24, targetColumn: 'Done' },
    { repo: 'ORNL/Camera-emulator', kind: 'pr', number: 1, targetColumn: 'Done' },

    // Incorporated (v4.3.1 — Milestone #15: 10-Year Cold-Cache & WSL 2 Perf, Predictive Diagnostics Fidelity, Mobile Language Selector & Java 25 LTS)
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 45, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 133, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 134, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 118, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 119, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 97, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 98, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 99, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 226, targetColumn: 'Done' },

    // Incorporated (v4.3.2 - v4.3.6 — Dual-Stream ABR Live HLS, Instant Fast-Link Startup, Dark-Mode WCAG AAA Parity, Academy Auto-Sync & Updater Hardening)
    { repo: 'ORNL/Camera-emulator', kind: 'pr', number: 2, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 135, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 136, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 137, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 138, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 139, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 140, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 141, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 142, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 120, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 121, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 122, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 123, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 124, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 125, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 126, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 127, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 128, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 100, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 101, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 102, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 103, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 232, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 233, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 230, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 235, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 236, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 237, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 238, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 239, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 240, targetColumn: 'Done' },

    // Incorporated (v4.3.7 — ConSys RFC 9110 Content-Type Gzip Unlock, Cellular WAN Speedups, Native Win PS5.1 Ed25519 Verifier, Linux Oneshot Backup Wait & Expanded WAN/Dark-Mode Regression)
    { repo: 'ORNL/osh-core', kind: 'pr', number: 20, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 143, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 145, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 129, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 130, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 104, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 105, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 231, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 241, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 242, targetColumn: 'Done' },

    // Incorporated (v4.3.8 Ramen — Windows oscar.bat stop Quiescence #234, Dark/Light WCAG AAA Contrast Fixes, RTL+Dark+Mobile / Reconnect / SWR Regression & Local Certifier Parity)
    { repo: 'ORNL/oscar', kind: 'issue', number: 234, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 243, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 244, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 131, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 132, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'issue', number: 106, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 107, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 146, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 245, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 133, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 246, targetColumn: 'Done' },

    // Incorporated (v4.3.9 Ramen — Pluggable Organization SOP & Customizable Training Flow #250, Consumer-Grade Core+Specialty Academy Redesign #251, Zero-Respawn End Session & Tunnel Orphan-Warning Fix #247)
    { repo: 'ORNL/oscar', kind: 'issue', number: 247, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 250, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 251, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 147, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 148, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 149, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 134, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 135, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 108, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 109, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 110, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 249, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 252, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 253, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 254, targetColumn: 'Done' },

    // Incorporated (Milestone #16 — v4.4.0–v4.4.4 Gelato: SCADA-Grade Unattended Field Robustness, Flat-Dir Sharding, Hands-Off Windows Runtime & Single-Pass Streaming Backup/Verify)
    { repo: 'ORNL/oscar', kind: 'pr', number: 227, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 228, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 229, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 21, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 46, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 150, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 151, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 152, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 136, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 137, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 138, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 111, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 112, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 113, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 262, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 263, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 264, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 265, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 248, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 255, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 256, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 257, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 258, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 259, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 260, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 261, targetColumn: 'Done' },

    // Incorporated (v4.4.4 Gelato — Single-Pass Streaming Backup/Verify #277 & /lane-view SWR Chart Blanking Fix #145)
    { repo: 'ORNL/oscar', kind: 'issue', number: 277, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 278, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 159, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'issue', number: 145, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 146, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 120, targetColumn: 'Done' },

    // Incorporated (v4.4.5 Gelato — Dedicated-Admin Windows GUI Maintenance Utility, Multi-Admin S4U Broker & Queued Backup-Wait Upgrades #274)
    { repo: 'ORNL/oscar', kind: 'issue', number: 274, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 279, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 160, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 147, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 121, targetColumn: 'Done' },

    // Incorporated (v4.4.6 Gelato — Windows 11 wsl-native Visual Media Refresh #275 & Backup-Cleanup Fast-Path)
    { repo: 'ORNL/oscar', kind: 'issue', number: 275, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 25, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 161, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 154, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 122, targetColumn: 'Done' },

    // Incorporated (v4.4.7–v4.5.1 Gelato — Multi-Arch PG 19, Headless macOS Appliance, Wave 4 Unified /admin Console #276, 11-Locale SOP & Legacy Module Pruning)
    { repo: 'ORNL/oscar', kind: 'issue', number: 276, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 285, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 22, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 47, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 166, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'issue', number: 157, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 160, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 289, targetColumn: 'Done' },

    // Incorporated (v4.5.2 Gelato — Neutron Safety Invariant, Admin/Host-Bridge Hardening, Replay Stream Lifecycle & Windows Maintenance Fixes)
    { repo: 'ORNL/osh-core', kind: 'pr', number: 23, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 48, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 169, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 162, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 21, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 291, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 292, targetColumn: 'Done' },

    // Incorporated (v4.5.3 Gelato — Parquet Pre-Staging & Bounded Caches, Coalescer/JDBC Safety, Aspect/HLS Reliability, Academy/Hub Hardening & Linux Maintenance Matrix)
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 49, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 170, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 163, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 22, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 293, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 171, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 164, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 294, targetColumn: 'Done' },

    // Incorporated (v4.5.4 Gelato — OSCAR-MIKE Phone Detector Integration, Per-Bucket Scoping, Hardened mobile-ingest Lifecycle & Opt-In Federation Hub L7 Route)
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 167, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 168, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 172, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 161, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 165, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 23, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 290, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 295, targetColumn: 'Done' },

    // Incorporated (v4.5.5–v4.5.10 Gelato — Admin Danger Zones & Audit Log, Stream Closure, Post-Occupancy Alarm Banner & Lima containerd, Request Logging & FFmpeg 8/j2mod 3.4, Material UI v9 / MUI X v9, Tailscale v1.106.5, Gradle 9.9.4 & Media Sync)
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 173, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 166, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 167, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 30, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 24, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 296, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 24, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 175, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 168, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-federation-hub', kind: 'pr', number: 25, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 31, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 297, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 169, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 176, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 298, targetColumn: 'Done' },
    { repo: 'ORNL/osh-core', kind: 'pr', number: 25, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 50, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 177, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 170, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 299, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 171, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 178, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 130, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 131, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 302, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 300, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 301, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 172, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 179, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 32, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 303, targetColumn: 'Done' },
    // Incorporated (v4.5.11 — Parquet Compaction Lock Escalation, Live Multi-Operator Wallboard Sync & Media Retention Resilience)
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 51, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 180, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 173, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 132, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 304, targetColumn: 'Done' },
    // Incorporated (v4.5.12 — Storage Maintenance Health, Event Media View Toggle, Compaction Headroom & APT Mirror Failover)
    { repo: 'ORNL/oscar', kind: 'issue', number: 305, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 306, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'issue', number: 307, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'issue', number: 174, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'issue', number: 133, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 52, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 181, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 175, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 134, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 135, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 308, targetColumn: 'Done' },
    // Incorporated (v4.5.13 — Strict <=1 Prior-Release Disk Pruning, Automated macOS Online fstrim, macOS diskutil Attach & 3-OS Autoinstall USB KVM Certification)
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 136, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 310, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 182, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 176, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 311, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 137, targetColumn: 'Done' },
    // Incorporated (v4.5.14 — 2-Page Duplex BIOS/Troubleshooting One-Sheet, Unified Troubleshooting Guide & 11-Language Contextual In-App Help)
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 183, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 177, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 312, targetColumn: 'Done' },
    // Incorporated (v4.5.15 — Mutated-IDs Cache, DAILY/24h Defrag, Post-Crash Auto-ANALYZE, Single-Backup Pruning & Zero-Downtime Upgrade Housekeeping)
    { repo: 'ORNL/oscar', kind: 'pr', number: 313, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 53, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 184, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 178, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 314, targetColumn: 'Done' },
    // Incorporated (v4.5.16 — 11-Language One-Download Guided Installer, Headless Appliance Console, Self-Healing USB Diagnostics & Enterprise EDR Hardening)
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 33, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 185, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 179, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 315, targetColumn: 'Done' },
    // Incorporated (v4.5.17 — SCADA 10-Year Ubuntu Host OS & Docker Security Patching, Zero-[trusted=yes] Air-Gapped GPG Bundles & /boot Telemetry)
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 180, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 186, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 316, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 317, targetColumn: 'Done' },
    // Incorporated (v4.6.0 Empanada — Tier 2 Unified Go CLI oscar-ctl, Native Wails v3 OSCAR Imager Desktop App, Issue #319 Fast-Fail RPM Init & Settings Audit Diagnostics)
    { repo: 'ORNL/oscar', kind: 'issue', number: 319, targetColumn: 'Done' },
    { repo: 'ORNL/osh-addons', kind: 'pr', number: 57, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 214, targetColumn: 'Done' },
    { repo: 'ORNL/osh-oakridge-modules', kind: 'pr', number: 216, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 205, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 206, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-viewer', kind: 'pr', number: 207, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-video-guides', kind: 'pr', number: 38, targetColumn: 'Done' },
    { repo: 'ORNL/oscar-regression', kind: 'pr', number: 145, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 332, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 333, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 334, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 335, targetColumn: 'Done' },
    { repo: 'ORNL/oscar', kind: 'pr', number: 336, targetColumn: 'Done' },
];

function ghGraphql(query, variables = {}) {
    const args = ['api', 'graphql', '-f', `query=${query}`];
    for (const [key, value] of Object.entries(variables)) {
        if (typeof value === 'number') {
            args.push('-F', `${key}=${value}`);
        } else {
            args.push('-f', `${key}=${value}`);
        }
    }
    const raw = execFileSync('gh', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    return JSON.parse(raw);
}

function resolveContentNodeId(repoFullName, kind, number) {
    const [owner, name] = repoFullName.split('/');
    const field = kind === 'pr' ? 'pullRequest' : 'issue';
    const data = ghGraphql(
        `query($owner: String!, $name: String!, $number: Int!) {
            repository(owner: $owner, name: $name) {
                ${field}(number: $number) { id title url state }
            }
        }`,
        { owner, name, number },
    );
    return data?.data?.repository?.[field] ?? null;
}

function main() {
    if (DRY_RUN) {
        console.log(`[dry-run] Validating ${BOARD_ITEMS.length} roadmap items across ${ORG_LOGIN}/*...`);
        for (const item of BOARD_ITEMS) {
            const node = resolveContentNodeId(item.repo, item.kind, item.number);
            if (!node) {
                throw new Error(`Could not resolve ${item.repo}#${item.number}`);
            }
            console.log(`  [${item.targetColumn}] ${item.repo}#${item.number} (${node.state}) — ${node.title}`);
        }
        console.log(`[dry-run] All ${BOARD_ITEMS.length} items resolved cleanly.`);
        return;
    }

    let orgData;
    try {
        orgData = ghGraphql(
            `query($login: String!) {
                organization(login: $login) {
                    id
                    projectsV2(first: 50) {
                        nodes { id number title url }
                    }
                }
            }`,
            { login: ORG_LOGIN },
        );
    } catch (error) {
        const stderr = String(error?.stderr || error?.message || error);
        if (stderr.includes('read:project') || stderr.includes('INSUFFICIENT_SCOPES')) {
            console.error(
                'GitHub CLI token is missing Projects v2 scopes.\n' +
                'Run once:\n' +
                '  gh auth refresh -h github.com -s project,read:project\n' +
                'Then re-run:\n' +
                '  node tools/sync-project-board.mjs',
            );
            process.exit(2);
        }
        throw error;
    }

    const org = orgData.data.organization;
    let project = org.projectsV2.nodes.find((candidate) => candidate.title === PROJECT_TITLE);
    if (!project) {
        const created = ghGraphql(
            `mutation($ownerId: ID!, $title: String!) {
                createProjectV2(input: { ownerId: $ownerId, title: $title }) {
                    projectV2 { id number title url }
                }
            }`,
            { ownerId: org.id, title: PROJECT_TITLE },
        );
        project = created.data.createProjectV2.projectV2;
        console.log(`Created GitHub Project v2 #${project.number}: ${project.url}`);
    } else {
        console.log(`Updating GitHub Project v2 #${project.number}: ${project.url}`);
    }

    // Link primary repositories to the Project v2 board for discoverability on each repo's Projects tab
    for (const repoName of ['oscar', 'osh-oakridge-modules', 'oscar-viewer', 'osh-core', 'osh-addons', 'oscar-regression']) {
        try {
            const repoInfo = ghGraphql(
                `query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { id } }`,
                { owner: ORG_LOGIN, name: repoName },
            );
            const repoId = repoInfo?.data?.repository?.id;
            if (repoId) {
                ghGraphql(
                    `mutation($projectId: ID!, $repositoryId: ID!) {
                        linkProjectV2ToRepository(input: { projectId: $projectId, repositoryId: $repositoryId }) {
                            repository { nameWithOwner }
                        }
                    }`,
                    { projectId: project.id, repositoryId: repoId },
                );
            }
        } catch {
            // Already linked or non-fatal
        }
    }

    const fieldsData = ghGraphql(
        `query($projectId: ID!) {
            node(id: $projectId) {
                ... on ProjectV2 {
                    fields(first: 30) {
                        nodes {
                            ... on ProjectV2SingleSelectField {
                                id
                                name
                                options { id name }
                            }
                        }
                    }
                }
            }
        }`,
        { projectId: project.id },
    );
    const statusField = fieldsData.data.node.fields.nodes.find((field) => field?.name === 'Status');

    for (const item of BOARD_ITEMS) {
        const content = resolveContentNodeId(item.repo, item.kind, item.number);
        if (!content) {
            console.warn(`Skipping unresolved ${item.repo}#${item.number}`);
            continue;
        }
        const added = ghGraphql(
            `mutation($projectId: ID!, $contentId: ID!) {
                addProjectV2ItemById(input: { projectId: $projectId, contentId: $contentId }) {
                    item { id }
                }
            }`,
            { projectId: project.id, contentId: content.id },
        );
        const itemId = added.data.addProjectV2ItemById.item.id;
        if (statusField) {
            const matchedOption = statusField.options.find((opt) =>
                opt.name.toLowerCase() === item.targetColumn.toLowerCase() ||
                (item.targetColumn === 'Done' && /done|incorporated|complete/i.test(opt.name)) ||
                (item.targetColumn === 'In Progress' && /progress|review|active/i.test(opt.name)) ||
                (item.targetColumn === 'Todo' && /todo|planned|backlog/i.test(opt.name)),
            );
            if (matchedOption) {
                ghGraphql(
                    `mutation($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
                        updateProjectV2ItemFieldValue(input: {
                            projectId: $projectId,
                            itemId: $itemId,
                            fieldId: $fieldId,
                            value: { singleSelectOptionId: $optionId }
                        }) {
                            projectV2Item { id }
                        }
                    }`,
                    {
                        projectId: project.id,
                        itemId,
                        fieldId: statusField.id,
                        optionId: matchedOption.id,
                    },
                );
            }
        }
        console.log(`Synced [${item.targetColumn}] ${item.repo}#${item.number}: ${content.title}`);
    }

    console.log(`\nProject board synchronized: ${project.url}`);
}

main();

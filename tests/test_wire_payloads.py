#!/usr/bin/env python3
"""Unit tests for schema-based *arr / Prowlarr payload builders."""

import json
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import wire_payloads  # noqa: E402


def field_map(payload):
    return {f["name"]: f.get("value") for f in payload.get("fields") or []}


SONARR_SAB_SCHEMA = [
    {
        "implementation": "Nzbget",
        "fields": [{"name": "category", "value": "tv"}],
    },
    {
        "enable": False,
        "protocol": "unknown",
        "priority": 0,
        "name": "",
        "implementation": "Sabnzbd",
        "configContract": "SabnzbdSettings",
        "presets": [{"name": "ignore-me"}],
        "fields": [
            {"name": "host", "value": "127.0.0.1", "type": "textbox"},
            {"name": "port", "value": 8080, "type": "textbox"},
            {"name": "useSsl", "value": False, "type": "checkbox"},
            {"name": "apiKey", "value": "", "type": "password"},
            {"name": "tvCategory", "value": "", "type": "textbox"},
            {"name": "recentTvPriority", "value": 0, "type": "select"},
        ],
    },
]

RADARR_SAB_SCHEMA = [
    {
        "enable": False,
        "implementation": "Sabnzbd",
        "configContract": "SabnzbdSettings",
        "fields": [
            {"name": "host", "value": "localhost"},
            {"name": "port", "value": 8080},
            {"name": "useSsl", "value": True},
            {"name": "apiKey", "value": ""},
            {"name": "movieCategory", "value": ""},
            {"name": "recentMoviePriority", "value": 1},
        ],
    }
]

PROWLARR_SCHEMA = [
    {
        "name": "",
        "syncLevel": "disabled",
        "implementation": "Lidarr",
        "configContract": "LidarrSettings",
        "fields": [{"name": "apiKey", "value": ""}],
    },
    {
        "name": "",
        "syncLevel": "disabled",
        "implementation": "Sonarr",
        "configContract": "SonarrSettings",
        "fields": [
            {"name": "prowlarrUrl", "value": ""},
            {"name": "baseUrl", "value": ""},
            {"name": "apiKey", "value": ""},
            {"name": "syncCategories", "value": [5000]},
            {"name": "syncRejectUnknown", "value": False},
        ],
    },
]


class DownloadClientPayloadTests(unittest.TestCase):
    def test_sonarr_v4_uses_tv_category_not_category(self):
        payload = wire_payloads.build_download_client(
            SONARR_SAB_SCHEMA, "sab-key-aaaaaaaa"
        )
        names = [f["name"] for f in payload["fields"]]
        self.assertEqual(payload["name"], "SABnzbd")
        self.assertTrue(payload["enable"])
        self.assertEqual(payload["protocol"], "usenet")
        self.assertEqual(payload["priority"], 1)
        self.assertEqual(payload["implementation"], "Sabnzbd")
        self.assertNotIn("presets", payload)
        self.assertIn("tvCategory", names)
        self.assertNotIn("category", names)
        fields = field_map(payload)
        self.assertEqual(fields["host"], "sabnzbd")
        self.assertEqual(fields["port"], 8080)
        self.assertIs(fields["useSsl"], False)
        self.assertEqual(fields["apiKey"], "sab-key-aaaaaaaa")
        self.assertEqual(fields["tvCategory"], "")
        self.assertEqual(fields["recentTvPriority"], 0)

    def test_radarr_v7_uses_movie_category_not_category(self):
        payload = wire_payloads.build_download_client(
            RADARR_SAB_SCHEMA, "sab-key-bbbbbbbb"
        )
        names = [f["name"] for f in payload["fields"]]
        self.assertIn("movieCategory", names)
        self.assertNotIn("tvCategory", names)
        self.assertNotIn("category", names)
        fields = field_map(payload)
        self.assertEqual(fields["host"], "sabnzbd")
        self.assertEqual(fields["port"], 8080)
        self.assertIs(fields["useSsl"], False)
        self.assertEqual(fields["apiKey"], "sab-key-bbbbbbbb")
        self.assertEqual(fields["movieCategory"], "")
        self.assertEqual(fields["recentMoviePriority"], 1)

    def test_missing_sabnzbd_implementation_exits(self):
        with self.assertRaises(SystemExit):
            wire_payloads.build_download_client(
                [{"implementation": "QBittorrent", "fields": []}], "k"
            )


class ProwlarrAppPayloadTests(unittest.TestCase):
    def test_updates_existing_fields_only(self):
        payload = wire_payloads.build_prowlarr_app(
            PROWLARR_SCHEMA,
            name="Sonarr",
            implementation="Sonarr",
            base_url="http://sonarr:8989",
            api_key="sonarr-key-cccc",
            sync_categories="5000,5010,5020",
        )
        self.assertEqual(payload["name"], "Sonarr")
        self.assertEqual(payload["syncLevel"], "fullSync")
        self.assertEqual(payload["implementation"], "Sonarr")
        fields = field_map(payload)
        self.assertEqual(fields["prowlarrUrl"], "http://prowlarr:9696")
        self.assertEqual(fields["baseUrl"], "http://sonarr:8989")
        self.assertEqual(fields["apiKey"], "sonarr-key-cccc")
        self.assertEqual(fields["syncCategories"], [5000, 5010, 5020])
        self.assertIs(fields["syncRejectUnknown"], False)
        names = [f["name"] for f in payload["fields"]]
        self.assertNotIn("madeUpField", names)


if __name__ == "__main__":
    unittest.main()

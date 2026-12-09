import json
import subprocess
import tempfile
import unittest
from dataclasses import replace
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

from photo_search.local_model import (
    _is_lm_studio_running,
    ensure_local_model,
    in_time_window,
    indexing_window_decision,
    is_local_model_loaded,
    load_indexing_override,
    local_model_state,
    save_indexing_override,
    unload_local_model,
    uses_lm_studio,
)
from photo_search.providers import IndexingSchedule, ModelProvider, default_provider
from photo_search.worker import (
    _confirm_model_reachable,
    resume_indexing_schedule,
    select_processing_provider,
    start_indexing_now,
    stop_indexing_now,
)
from photo_search.qwen import ModelProviderError


class LocalModelTests(unittest.TestCase):
    def setUp(self):
        self.provider = ModelProvider('local', 'Local', 'local', 'http://127.0.0.1:1234/v1',
                                      'qwen3.8-27b-uncensored', 'test')
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.calls = []
        self.loaded = False
        self.installed = [{'type': 'llm', 'modelKey': self.provider.model, 'vision': True}]

    def run_lms(self, command, **kwargs):
        args = command[1:]
        self.calls.append(args)
        output = ''
        if args[0] == 'ps':
            output = json.dumps([{'identifier': self.provider.model}] if self.loaded else [])
        if args[0] == 'ls':
            output = json.dumps(self.installed)
        if args[0] == 'load':
            self.loaded = True
        return subprocess.CompletedProcess(command, 0, output, '')

    def prepare(self):
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model.subprocess.run', side_effect=self.run_lms):
            ensure_local_model(self.provider)

    def test_cold_server_loads_only_configured_installed_model_and_verifies(self):
        self.prepare()
        self.assertEqual(self.calls[0], ['server', 'start', '--port', '1234', '--bind', '127.0.0.1'])
        self.assertEqual([c[0] for c in self.calls], ['server', 'ps', 'ls', 'load', 'ps'])
        self.assertIn(self.provider.model, self.calls[3])
        self.assertNotIn('get', [c[0] for c in self.calls])
        self.assertNotIn('unload', [c[0] for c in self.calls])

    def test_already_loaded_does_not_reload(self):
        self.loaded = True
        self.prepare()
        self.assertEqual([c[0] for c in self.calls], ['server', 'ps'])

    def test_missing_model_fails_without_downloading_or_selecting_another(self):
        self.installed = [{'type': 'llm', 'modelKey': 'another-model', 'vision': True}]
        with self.assertRaisesRegex(RuntimeError, 'not installed'):
            self.prepare()
        self.assertEqual([c[0] for c in self.calls], ['server', 'ps', 'ls'])

    def test_text_only_model_is_rejected(self):
        self.installed[0]['vision'] = False
        with self.assertRaisesRegex(RuntimeError, 'does not support images'):
            self.prepare()

    def test_default_provider_is_local_qwen_27b(self):
        provider = default_provider()
        self.assertEqual(provider.id, 'qwen-local-35b-a3b')
        self.assertEqual(provider.model, 'qwen3.5-35b-a3b-uncensored')
        self.assertFalse(provider.requires_tailscale)
        self.assertTrue(uses_lm_studio(provider))

    def test_cloud_tunnel_and_other_servers_are_not_started(self):
        remote = ModelProvider('qwen-4090', 'Qwen 4090', 'local', 'http://127.0.0.1:18000/v1',
                               'qwen3.8-27b-fp8', 'qwen-vlm', requires_tailscale=True)
        excluded = [remote, replace(self.provider, kind='cloud'),
                    replace(self.provider, requires_tailscale=True)]
        excluded += [replace(self.provider, base_url=url) for url in [
            'http://remote.example:1234/v1', 'http://127.0.0.1:18000/v1',
            'https://127.0.0.1:1234/v1', 'http://127.0.0.1:1234/other']]
        with patch('photo_search.local_model.subprocess.run') as run:
            for provider in excluded:
                self.assertFalse(uses_lm_studio(provider))
                ensure_local_model(provider)
            run.assert_not_called()

    def test_cli_failure_and_timeout_are_reported(self):
        for error in [OSError('no service'), subprocess.TimeoutExpired('lms', 30)]:
            with self.subTest(error=error), \
                 patch('photo_search.local_model.APP_HOME', self.root), \
                 patch('photo_search.local_model.ensure_app_dirs'), \
                 patch('photo_search.local_model.Path.is_file', return_value=True), \
                 patch('photo_search.local_model.subprocess.run', side_effect=error):
                with self.assertRaisesRegex(RuntimeError, 'LM Studio server failed'):
                    ensure_local_model(self.provider)

    def test_probe_retries_transient_errors_and_rejects_missing_model(self):
        ready = {'data': [{'id': self.provider.model}]}
        with patch('photo_search.worker.QwenClient') as client:
            client.return_value.models.side_effect = [RuntimeError('timeout'), ready]
            _confirm_model_reachable(self.provider)
            self.assertEqual(client.return_value.models.call_count, 2)
        with patch('photo_search.worker.QwenClient') as client:
            client.return_value.models.return_value = {'data': [{'id': 'wrong-model'}]}
            with self.assertRaisesRegex(RuntimeError, 'does not offer'):
                _confirm_model_reachable(self.provider)
            self.assertEqual(client.return_value.models.call_count, 3)

    def test_preferred_remote_recovers_on_the_next_batch(self):
        preferred = ModelProvider('qwen-4090', 'Qwen 4090', 'local', 'http://127.0.0.1:18000/v1',
                                  'qwen3.8-27b-fp8', 'qwen-vlm', requires_tailscale=True)
        state = {}
        with patch('photo_search.worker.write_worker_status'), \
             patch('photo_search.worker._confirm_model_reachable') as probe:
            probe.side_effect = ModelProviderError('connection refused')
            self.assertEqual(select_processing_provider(preferred, self.provider, state), self.provider)
            self.assertIn('connection refused', state['fallback_reason'])
            probe.side_effect = None
            self.assertEqual(select_processing_provider(preferred, self.provider, state), preferred)
            self.assertNotIn('fallback_reason', state)
            self.assertEqual(state['requested_provider_id'], preferred.id)

    def test_manual_selection_does_not_probe_a_different_provider(self):
        with patch('photo_search.worker._confirm_model_reachable') as probe:
            self.assertEqual(select_processing_provider(self.provider, None, {}), self.provider)
            probe.assert_not_called()

    def test_fallback_cannot_send_photos_to_another_host(self):
        preferred = ModelProvider('qwen-4090', 'Qwen 4090', 'local', 'http://127.0.0.1:18000/v1',
                                  'qwen3.8-27b-fp8', 'qwen-vlm', requires_tailscale=True)
        with self.assertRaisesRegex(ValueError, 'local LM Studio'):
            select_processing_provider(preferred, replace(self.provider, base_url='https://remote.invalid/v1'), {})

    def test_successful_cli_exit_must_actually_load_model(self):
        def no_load(command, **kwargs):
            result = self.run_lms(command, **kwargs)
            if command[1] == 'load':
                self.loaded = False
            return result
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model.subprocess.run', side_effect=no_load):
            with self.assertRaisesRegex(RuntimeError, 'did not load'):
                ensure_local_model(self.provider)

    def test_overnight_window_handles_daytime_wraparound_idle_and_power(self):
        schedule = IndexingSchedule(overnight_only=True, start_hour=2, end_hour=7,
                                    min_idle_seconds=300, require_ac_power=True)
        self.assertTrue(in_time_window(23, 23, 7))
        self.assertTrue(in_time_window(4, 23, 7))
        self.assertFalse(in_time_window(14, 23, 7))

        # Daytime is deferred
        allowed, reason = indexing_window_decision(
            schedule, now=datetime(2026, 6, 1, 14, 30), idle_seconds=900, on_ac_power=True, battery_percent=100
        )
        self.assertFalse(allowed)
        self.assertIn('02:00–07:00', reason)

        # Overnight but user actively typing/moving mouse is deferred
        allowed, reason = indexing_window_decision(
            schedule, now=datetime(2026, 6, 1, 3, 15), idle_seconds=45, on_ac_power=True, battery_percent=100
        )
        self.assertFalse(allowed)
        self.assertIn('Mac is active', reason)

        # Overnight + idle but unplugged on battery is deferred when AC required
        allowed, reason = indexing_window_decision(
            schedule, now=datetime(2026, 6, 1, 3, 15), idle_seconds=600, on_ac_power=False, battery_percent=80
        )
        self.assertFalse(allowed)
        self.assertIn('AC power', reason)

        # Overnight + idle + AC power is allowed
        allowed, _ = indexing_window_decision(
            schedule, now=datetime(2026, 6, 1, 3, 15), idle_seconds=600, on_ac_power=True, battery_percent=100
        )
        self.assertTrue(allowed)

        # Forced env override bypasses schedule
        with patch.dict('os.environ', {'PHOTO_SEARCH_FORCE_LOCAL_MODEL': '1'}):
            allowed, _ = indexing_window_decision(
                schedule, now=datetime(2026, 6, 1, 14, 30), idle_seconds=0, on_ac_power=False, battery_percent=20
            )
            self.assertTrue(allowed)

    def test_unload_local_model_only_unloads_configured_model_when_loaded(self):
        self.loaded = True
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model._lm_studio_api_v0_model_state', return_value='loaded'), \
             patch('photo_search.local_model.subprocess.run', side_effect=self.run_lms):
            self.assertTrue(unload_local_model(self.provider))
        self.assertEqual([c[0] for c in self.calls], ['ps', 'unload'])
        self.assertEqual(self.calls[1], ['unload', self.provider.model])

    def test_unload_local_model_skips_lms_when_lm_studio_is_stopped(self):
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model._lm_studio_api_v0_model_state', return_value=None), \
             patch('photo_search.local_model._is_lm_studio_running', return_value=False), \
             patch('photo_search.local_model.subprocess.run', side_effect=self.run_lms) as run:
            self.assertFalse(unload_local_model(self.provider))
        run.assert_not_called()

    def test_unload_local_model_skips_lms_when_api_reports_unloaded(self):
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model._lm_studio_api_v0_model_state', return_value='unloaded'), \
             patch('photo_search.local_model.subprocess.run', side_effect=self.run_lms) as run:
            self.assertFalse(unload_local_model(self.provider))
        run.assert_not_called()

    def test_local_model_state_skips_lms_when_lm_studio_is_stopped_and_uses_lms_when_running(self):
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model._read_managed_llama_pid', return_value=None), \
             patch('photo_search.local_model._lm_studio_api_v0_model_state', return_value=None), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model._is_lm_studio_running', return_value=False), \
             patch('photo_search.local_model.subprocess.run', side_effect=self.run_lms) as run:
            self.assertEqual(local_model_state(self.provider), 'unloaded')
        run.assert_not_called()

        self.loaded = True
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model._read_managed_llama_pid', return_value=None), \
             patch('photo_search.local_model._lm_studio_api_v0_model_state', return_value=None), \
             patch('photo_search.local_model.Path.is_file', return_value=True), \
             patch('photo_search.local_model._is_lm_studio_running', return_value=True), \
             patch('photo_search.local_model.subprocess.run', side_effect=self.run_lms):
            self.assertEqual(local_model_state(self.provider), 'loaded')
        self.assertEqual(self.calls, [['ps', '--json']])

    def test_is_lm_studio_running_verifies_pid_and_greeting(self):
        info_path = self.root / 'http-server.json'
        with patch('photo_search.local_model._lm_studio_server_info_path', return_value=info_path):
            self.assertFalse(_is_lm_studio_running())

            info_path.write_text(json.dumps({'host': '127.0.0.1', 'pid': 999999, 'port': 41343}), encoding='utf-8')
            with patch('photo_search.local_model.os.kill', side_effect=ProcessLookupError), \
                 patch('photo_search.local_model._probe_lm_studio_greeting') as probe:
                self.assertFalse(_is_lm_studio_running())
                probe.assert_not_called()

            with patch('photo_search.local_model.os.kill', return_value=None), \
                 patch('photo_search.local_model._probe_lm_studio_greeting', return_value=False):
                self.assertFalse(_is_lm_studio_running())

            with patch('photo_search.local_model.os.kill', return_value=None), \
                 patch('photo_search.local_model._probe_lm_studio_greeting', return_value=True) as probe:
                self.assertTrue(_is_lm_studio_running())
                probe.assert_called_once_with('127.0.0.1', 41343, timeout=1.0)

    def test_indexing_override_run_now_and_paused_precedence(self):
        schedule = IndexingSchedule(overnight_only=True, start_hour=2, end_hour=7,
                                    min_idle_seconds=300, require_ac_power=True)
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'):
            self.assertEqual(load_indexing_override(), 'auto')

            save_indexing_override('run_now')
            self.assertEqual(load_indexing_override(), 'run_now')
            allowed, reason = indexing_window_decision(
                schedule, now=datetime(2026, 6, 1, 14, 30), idle_seconds=0, on_ac_power=False, battery_percent=20
            )
            self.assertTrue(allowed)
            self.assertIn('Started manually', reason)

            save_indexing_override('paused')
            allowed, reason = indexing_window_decision(
                schedule, now=datetime(2026, 6, 1, 3, 15), idle_seconds=900, on_ac_power=True, battery_percent=100
            )
            self.assertFalse(allowed)
            self.assertIn('Paused manually', reason)

            save_indexing_override('auto')
            self.assertEqual(load_indexing_override(), 'auto')
            self.assertFalse((self.root / 'indexing-override.json').exists())

    def test_is_local_model_loaded_reads_api_v0_state(self):
        class FakeResponse:
            def __init__(self, body):
                self.body = json.dumps(body).encode('utf-8')

            def read(self):
                return self.body

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model._read_managed_llama_pid', return_value=None), \
             patch('photo_search.local_model.urllib.request.urlopen',
                   return_value=FakeResponse({'data': [{'id': self.provider.model, 'state': 'not-loaded'}]})):
            self.assertEqual(local_model_state(self.provider), 'unloaded')
            self.assertFalse(is_local_model_loaded(self.provider))

        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model._read_managed_llama_pid', return_value=None), \
             patch('photo_search.local_model.urllib.request.urlopen',
                   return_value=FakeResponse({'data': [{'id': self.provider.model, 'state': 'loading'}]})):
            self.assertEqual(local_model_state(self.provider), 'loading')
            self.assertFalse(is_local_model_loaded(self.provider))

        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model._read_managed_llama_pid', return_value=None), \
             patch('photo_search.local_model.urllib.request.urlopen',
                   return_value=FakeResponse({'data': [{'id': self.provider.model, 'state': 'loaded'}]})):
            self.assertEqual(local_model_state(self.provider), 'loaded')
            self.assertTrue(is_local_model_loaded(self.provider))

    def test_start_stop_and_resume_indexing_control_lifecycle(self):
        schedule = IndexingSchedule(overnight_only=True, start_hour=2, end_hour=7,
                                    min_idle_seconds=300, require_ac_power=True)
        status_path = self.root / 'worker-status.json'
        lock_path = self.root / 'worker.lock'
        with patch('photo_search.local_model.APP_HOME', self.root), \
             patch('photo_search.local_model.ensure_app_dirs'), \
             patch('photo_search.worker.APP_HOME', self.root), \
             patch('photo_search.worker.WORKER_STATUS_PATH', status_path), \
             patch('photo_search.worker.LOCK_PATH', lock_path), \
             patch('photo_search.worker.ensure_app_dirs'), \
             patch('photo_search.worker._read_sync_role', return_value='writer'), \
             patch('photo_search.worker.load_provider', return_value=self.provider), \
             patch('photo_search.worker.load_indexing_schedule', return_value=schedule), \
             patch('photo_search.worker.unload_local_model', return_value=True) as unload_mock, \
             patch('photo_search.worker.local_model_state', side_effect=['unloaded', 'loading', 'unloaded', 'unloaded', 'unloaded']), \
             patch('photo_search.worker._kickstart_worker_agent', return_value=True) as kick_mock, \
             patch('photo_search.worker._stop_running_worker_process', return_value=True) as stop_mock:
            # Start immediately sets run_now, marks loading_model, and kickstarts worker non-blockingly.
            started = start_indexing_now()
            self.assertEqual(started['override'], 'run_now')
            self.assertEqual(started['stage'], 'loading_model')
            self.assertEqual(started['model_state'], 'loading')
            kick_mock.assert_called_once()

            # Stop outside overnight window returns to 'auto' (preserves overnight schedule) and unloads model.
            with patch('photo_search.worker.in_time_window', return_value=False), \
                 patch('photo_search.worker.indexing_window_decision', return_value=(False, 'Outside overnight window.')):
                stopped_day = stop_indexing_now()
            self.assertEqual(stopped_day['override'], 'auto')
            self.assertEqual(stopped_day['stage'], 'scheduled_overnight')
            stop_mock.assert_called_once()
            unload_mock.assert_called_once_with(self.provider)

            # Stop inside overnight window sets 'paused' even when active/on battery so launchd won't reload.
            with patch('photo_search.worker.in_time_window', return_value=True), \
                 patch('photo_search.worker.indexing_window_decision', return_value=(False, 'Mac is active.')):
                stopped_night = stop_indexing_now()
            self.assertEqual(stopped_night['override'], 'paused')
            self.assertEqual(stopped_night['stage'], 'paused_manual')

            # Resume clears manual pause back to 'auto'.
            with patch('photo_search.worker.indexing_window_decision', return_value=(False, 'Outside overnight window.')):
                resumed = resume_indexing_schedule()
            self.assertEqual(resumed['override'], 'auto')
            self.assertEqual(resumed['stage'], 'scheduled_overnight')

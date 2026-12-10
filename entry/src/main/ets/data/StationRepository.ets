import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import {
  AppSettings,
  BackupResult,
  copySettings,
  copyStation,
  createDefaultSettings,
  Station,
  StreamLine,
  StationBackup,
  PortableSettings
} from '../models/Station';
import { PRESET_STATIONS } from './PresetStations';
import { orderStationsByBackup } from '../utils/BackupModel';
import { BluetoothBinding } from '../utils/BluetoothBindings';
import { migrateLegacyStreamUrl } from '../utils/StreamUrlRepair';

const PREFERENCES_NAME: string = 'qyfm_store';
const STATIONS_KEY: string = 'stations';
const SETTINGS_KEY: string = 'settings';
const BACKUP_SCHEMA_VERSION: number = 2;

interface MigratedStationList {
  stations: Station[];
  changed: boolean;
}

function normalizeBluetoothBindings(bindings: BluetoothBinding[] | undefined): BluetoothBinding[] {
  if (!Array.isArray(bindings)) {
    return [];
  }
  return bindings
    .filter((binding: BluetoothBinding): boolean =>
      typeof binding.deviceId === 'string' && binding.deviceId.trim().length > 0)
    .slice(0, 3)
    .map((binding: BluetoothBinding): BluetoothBinding => {
      return {
        deviceId: binding.deviceId.trim(),
        deviceName: typeof binding.deviceName === 'string' ? binding.deviceName.trim() : '',
        autoPlay: binding.autoPlay === true,
        lastConnectedAt: Number.isFinite(binding.lastConnectedAt) ? binding.lastConnectedAt : 0
      };
    });
}

export class StationRepository {
  private store: preferences.Preferences | undefined = undefined;

  async init(context: common.Context): Promise<void> {
    this.store = await preferences.getPreferences(context, PREFERENCES_NAME);
  }

  private requireStore(): preferences.Preferences {
    if (this.store === undefined) {
      throw new Error('StationRepository 尚未初始化');
    }
    return this.store;
  }

  async loadStations(): Promise<Station[]> {
    const store = this.requireStore();
    const raw = await store.get(STATIONS_KEY, '');
    if (typeof raw !== 'string' || raw.length === 0) {
      const defaults = PRESET_STATIONS.map((station: Station) => copyStation(station));
      await this.saveStations(defaults);
      return defaults;
    }
    try {
      const parsed = JSON.parse(raw) as Station[];
      if (!Array.isArray(parsed)) {
        return PRESET_STATIONS.map((station: Station) => copyStation(station));
      }
      const ordered: Station[] = [];
      const seen = new Set<string>();
      parsed.forEach((station: Station) => {
        if (station.id.length === 0 || seen.has(station.id)) {
          return;
        }
        seen.add(station.id);
        ordered.push(copyStation(station));
      });
      const migrated = this.migrateStations(ordered);
      if (migrated.changed) {
        await this.saveStations(migrated.stations);
      }
      return migrated.stations.length > 0
        ? migrated.stations
        : PRESET_STATIONS.map((station: Station) => copyStation(station));
    } catch (error) {
      const businessError = error as BusinessError;
      console.error(`读取电台列表失败: ${businessError.message}`);
      return PRESET_STATIONS.map((station: Station) => copyStation(station));
    }
  }

  async saveStations(stations: Station[]): Promise<void> {
    const store = this.requireStore();
    const migrated = this.migrateStations(stations);
    await store.put(STATIONS_KEY, JSON.stringify(migrated.stations));
    await store.flush();
  }

  private migrateStations(stations: Station[]): MigratedStationList {
    let changed = false;
    const migrated = stations.map((station: Station): Station => {
      const copy = copyStation(station);
      const stablePrimary = migrateLegacyStreamUrl(copy.streamUrl);
      if (stablePrimary !== copy.streamUrl) {
        copy.streamUrl = stablePrimary;
        changed = true;
      }
      if (Array.isArray(copy.streamLines)) {
        copy.streamLines = copy.streamLines.map((line: StreamLine): StreamLine => {
          const stableLineUrl = migrateLegacyStreamUrl(line.url);
          if (stableLineUrl !== line.url) {
            changed = true;
          }
          return {
            id: line.id,
            name: line.name,
            url: stableLineUrl,
            priority: line.priority,
            isStable: line.isStable || stableLineUrl !== line.url
          };
        });
      }
      return copy;
    });
    return {
      stations: migrated,
      changed: changed
    };
  }

  async loadSettings(): Promise<AppSettings> {
    const store = this.requireStore();
    const raw = await store.get(SETTINGS_KEY, '');
    if (typeof raw !== 'string' || raw.length === 0) {
      return createDefaultSettings();
    }
    try {
      const parsed = JSON.parse(raw) as AppSettings;
      const defaults = createDefaultSettings();
      return {
        autoUpdate: parsed.autoUpdate ?? defaults.autoUpdate,
        autoResume: parsed.autoResume ?? defaults.autoResume,
        resumeWindowMinutes: parsed.resumeWindowMinutes ?? defaults.resumeWindowMinutes,
        editMode: parsed.editMode ?? defaults.editMode,
        editStreamUrl: parsed.editStreamUrl ?? defaults.editStreamUrl,
        themeId: parsed.themeId ?? defaults.themeId,
        dynamicColor: parsed.dynamicColor ?? defaults.dynamicColor,
        transparentUi: parsed.transparentUi ?? defaults.transparentUi,
        clickStationToPlay: parsed.clickStationToPlay ?? defaults.clickStationToPlay,
        autoPlayOnLaunch: parsed.autoPlayOnLaunch ?? defaults.autoPlayOnLaunch,
        playbackMemory: parsed.playbackMemory ?? defaults.playbackMemory,
        fastStart: parsed.fastStart ?? defaults.fastStart,
        largeBuffer: parsed.largeBuffer ?? defaults.largeBuffer,
        pauseOnUnplug: parsed.pauseOnUnplug ?? defaults.pauseOnUnplug,
        pauseOnBluetoothDisconnect:
          parsed.pauseOnBluetoothDisconnect ?? defaults.pauseOnBluetoothDisconnect,
        autoPlayOnBluetoothConnect:
          parsed.autoPlayOnBluetoothConnect ?? defaults.autoPlayOnBluetoothConnect,
        icecastCompatibility: parsed.icecastCompatibility ?? defaults.icecastCompatibility,
        ffmpegDecoder: parsed.ffmpegDecoder ?? defaults.ffmpegDecoder,
        lastStationId: parsed.lastStationId ?? defaults.lastStationId,
        webdavUrl: parsed.webdavUrl ?? defaults.webdavUrl,
        webdavUser: parsed.webdavUser ?? defaults.webdavUser,
        webdavPassword: parsed.webdavPassword ?? defaults.webdavPassword,
        webdavFile: (parsed.webdavFile ?? defaults.webdavFile).replace(/\.[^.]+$/, '.zip'),
        bluetoothBindings: normalizeBluetoothBindings(parsed.bluetoothBindings)
      };
    } catch (error) {
      const businessError = error as BusinessError;
      console.error(`读取设置失败: ${businessError.message}`);
      return createDefaultSettings();
    }
  }

  async saveSettings(settings: AppSettings): Promise<void> {
    const store = this.requireStore();
    await store.put(SETTINGS_KEY, JSON.stringify(copySettings(settings)));
    await store.flush();
  }

  exportBackup(stations: Station[], settings: AppSettings): string {
    const stationOrder: string[] = stations.map((station: Station) => station.id);
    const portableSettings: PortableSettings = {
      autoUpdate: settings.autoUpdate,
      autoResume: settings.autoResume,
      resumeWindowMinutes: settings.resumeWindowMinutes,
      editMode: settings.editMode,
      editStreamUrl: settings.editStreamUrl,
      themeId: settings.themeId,
      dynamicColor: settings.dynamicColor,
      transparentUi: settings.transparentUi,
      clickStationToPlay: settings.clickStationToPlay,
      autoPlayOnLaunch: settings.autoPlayOnLaunch,
      playbackMemory: settings.playbackMemory,
      fastStart: settings.fastStart,
      largeBuffer: settings.largeBuffer,
      pauseOnUnplug: settings.pauseOnUnplug,
      pauseOnBluetoothDisconnect: settings.pauseOnBluetoothDisconnect,
      autoPlayOnBluetoothConnect: settings.autoPlayOnBluetoothConnect,
      icecastCompatibility: settings.icecastCompatibility,
      ffmpegDecoder: settings.ffmpegDecoder,
      lastStationId: settings.lastStationId,
      webdavUrl: settings.webdavUrl,
      webdavUser: settings.webdavUser,
      webdavFile: settings.webdavFile,
      bluetoothBindings: settings.bluetoothBindings.map(
        (binding: BluetoothBinding): BluetoothBinding => {
          return {
            deviceId: binding.deviceId,
            deviceName: binding.deviceName,
            autoPlay: binding.autoPlay,
            lastConnectedAt: binding.lastConnectedAt
          };
        }
      )
    };
    const backup: StationBackup = {
      schemaVersion: BACKUP_SCHEMA_VERSION,
      app: 'QYFM HarmonyOS',
      appVersion: '1.0.54',
      exportedAt: new Date().toISOString(),
      stationOrder: stationOrder,
      stations: stations.map((station: Station) => copyStation(station)),
      settings: portableSettings
    };
    return JSON.stringify(backup);
  }

  parseBackup(text: string): BackupResult {
    const backup = JSON.parse(text) as StationBackup;
    if (backup.schemaVersion !== BACKUP_SCHEMA_VERSION || !Array.isArray(backup.stations)) {
      throw new Error('不是受支持的 QYFM HarmonyOS 备份');
    }

    const unique = new Map<string, Station>();
    backup.stations.forEach((station: Station) => {
      if (station.id.length > 0 && station.name.length > 0 && station.streamUrl.length > 0) {
        unique.set(station.id, copyStation(station));
      }
    });

    const ordered = orderStationsByBackup(
      Array.from(unique.values()),
      Array.isArray(backup.stationOrder) ? backup.stationOrder : []
    );

    const defaultSettings = createDefaultSettings();
    if (backup.settings !== undefined) {
      defaultSettings.autoUpdate = backup.settings.autoUpdate ?? defaultSettings.autoUpdate;
      defaultSettings.autoResume = backup.settings.autoResume ?? defaultSettings.autoResume;
      defaultSettings.resumeWindowMinutes =
        backup.settings.resumeWindowMinutes ?? defaultSettings.resumeWindowMinutes;
      defaultSettings.editMode = backup.settings.editMode ?? defaultSettings.editMode;
      defaultSettings.editStreamUrl = backup.settings.editStreamUrl ?? defaultSettings.editStreamUrl;
      defaultSettings.themeId = backup.settings.themeId ?? defaultSettings.themeId;
      defaultSettings.dynamicColor = backup.settings.dynamicColor ?? defaultSettings.dynamicColor;
      defaultSettings.transparentUi = backup.settings.transparentUi ?? defaultSettings.transparentUi;
      defaultSettings.clickStationToPlay =
        backup.settings.clickStationToPlay ?? defaultSettings.clickStationToPlay;
      defaultSettings.autoPlayOnLaunch =
        backup.settings.autoPlayOnLaunch ?? defaultSettings.autoPlayOnLaunch;
      defaultSettings.playbackMemory = backup.settings.playbackMemory ?? defaultSettings.playbackMemory;
      defaultSettings.fastStart = backup.settings.fastStart ?? defaultSettings.fastStart;
      defaultSettings.largeBuffer = backup.settings.largeBuffer ?? defaultSettings.largeBuffer;
      defaultSettings.pauseOnUnplug = backup.settings.pauseOnUnplug ?? defaultSettings.pauseOnUnplug;
      defaultSettings.pauseOnBluetoothDisconnect =
        backup.settings.pauseOnBluetoothDisconnect ?? defaultSettings.pauseOnBluetoothDisconnect;
      defaultSettings.autoPlayOnBluetoothConnect =
        backup.settings.autoPlayOnBluetoothConnect ?? defaultSettings.autoPlayOnBluetoothConnect;
      defaultSettings.icecastCompatibility =
        backup.settings.icecastCompatibility ?? defaultSettings.icecastCompatibility;
      defaultSettings.ffmpegDecoder =
        backup.settings.ffmpegDecoder ?? defaultSettings.ffmpegDecoder;
      defaultSettings.lastStationId = backup.settings.lastStationId ?? defaultSettings.lastStationId;
      defaultSettings.webdavUrl = backup.settings.webdavUrl ?? defaultSettings.webdavUrl;
      defaultSettings.webdavUser = backup.settings.webdavUser ?? defaultSettings.webdavUser;
      defaultSettings.webdavFile = backup.settings.webdavFile ?? defaultSettings.webdavFile;
      defaultSettings.bluetoothBindings =
        normalizeBluetoothBindings(backup.settings.bluetoothBindings);
    }
    return {
      stations: ordered,
      settings: defaultSettings
    };
  }
}

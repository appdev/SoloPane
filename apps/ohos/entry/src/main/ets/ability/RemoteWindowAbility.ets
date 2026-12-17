import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { window } from '@kit.ArkUI';
import { image } from '@kit.ImageKit';

import { FULL_DESKTOP_WINDOW_ID } from '../model/Models';
import { SessionStore } from '../service/SessionStore';

function drawRoundedRectPath(
  ctx: OffscreenCanvasRenderingContext2D,
  x: number,
  y: number,
  w: number,
  h: number,
  r: number
): void {
  const rad = Math.min(r, w * 0.5, h * 0.5);
  ctx.beginPath();
  ctx.moveTo(x + rad, y);
  ctx.lineTo(x + w - rad, y);
  ctx.arcTo(x + w, y, x + w, y + rad, rad);
  ctx.lineTo(x + w, y + h - rad);
  ctx.arcTo(x + w, y + h, x + w - rad, y + h, rad);
  ctx.lineTo(x + rad, y + h);
  ctx.arcTo(x, y + h, x, y + h - rad, rad);
  ctx.lineTo(x, y + rad);
  ctx.arcTo(x, y, x + rad, y, rad);
  ctx.closePath();
}

export default class RemoteWindowAbility extends UIAbility {
  private winObj: window.Window | null = null;
  private windowId: number = FULL_DESKTOP_WINDOW_ID;
  private bundleId: string = '';
  private appTitle: string = 'OpenUU Remote Window';
  private initialLogicalW: number = 1280;
  private initialLogicalH: number = 800;
  private cachedBasePixelMap: image.PixelMap | null = null;
  private cachedBadgePixelMap: image.PixelMap | null = null;
  private currentUnreadCount: number = 0;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    if (want.parameters !== undefined) {
      const wid = want.parameters['windowId'];
      if (typeof wid === 'number') {
        this.windowId = wid;
      }
      const bid = want.parameters['bundleId'];
      if (typeof bid === 'string' && bid.length > 0) {
        this.bundleId = bid;
      }
      const title = want.parameters['appTitle'];
      if (typeof title === 'string' && title.length > 0) {
        this.appTitle = title;
      }
      const lw = want.parameters['logicalW'];
      if (typeof lw === 'number' && lw > 0) {
        this.initialLogicalW = lw;
      }
      const lh = want.parameters['logicalH'];
      if (typeof lh === 'number' && lh > 0) {
        this.initialLogicalH = lh;
      }
    }
  }

  private applyBorderlessChrome(): void {
    if (this.winObj === null) {
      return;
    }
    try {
      this.winObj.setWindowDecorVisible(false);
    } catch (_) {
      // Ignore on unsupported devices
    }
    try {
      this.winObj.setWindowTitleButtonVisible(false, false, false);
    } catch (_) {
      // Ignore on unsupported devices
    }
    this.winObj.setTitleAndDockHoverShown(false, true).catch(() => {});
    this.winObj.setWindowCornerRadius(12).catch(() => {});
  }

  private async decodePixelMapFromBuffer(buf: ArrayBuffer, size: number): Promise<image.PixelMap | null> {
    try {
      const imgSource = image.createImageSource(buf);
      const opts: image.DecodingOptions = {
        desiredSize: { width: size, height: size }
      };
      return await imgSource.createPixelMap(opts);
    } catch (_) {
      return null;
    }
  }

  private compositeIconPixelMap(
    basePm: image.PixelMap | null,
    badgePm: image.PixelMap | null,
    unreadCount: number
  ): image.PixelMap | null {
    try {
      const size = 256;
      const offCanvas = new OffscreenCanvas(size, size);
      const settings = new RenderingContextSettings(true);
      const ctx = offCanvas.getContext('2d', settings);
      ctx.clearRect(0, 0, size, size);

      // 1. Base remote app icon (or clean OpenUU fallback squircle)
      if (basePm !== null) {
        ctx.drawImage(basePm, 8, 8, 240, 240);
      } else if (badgePm !== null) {
        ctx.drawImage(badgePm, 8, 8, 240, 240);
      } else {
        drawRoundedRectPath(ctx, 16, 16, 224, 224, 48);
        ctx.fillStyle = '#007AFF';
        ctx.fill();
      }

      // 2. Bottom-right OpenUU corner badge (matches macOS IconCompositor.compositeWithOpenUUBadge)
      if (badgePm !== null && basePm !== null) {
        const badgeSize = 96;
        const margin = 8;
        const bx = size - badgeSize - margin;
        const by = size - badgeSize - margin;

        // Crisp white squircle rim + drop shadow so OpenUU mark pops on both light and dark app icons
        ctx.save();
        ctx.shadowColor = 'rgba(0, 0, 0, 0.45)';
        ctx.shadowBlur = 10;
        ctx.shadowOffsetY = 3;
        drawRoundedRectPath(ctx, bx - 4, by - 4, badgeSize + 8, badgeSize + 8, 24);
        ctx.fillStyle = '#FFFFFF';
        ctx.fill();
        ctx.restore();

        // Clip and draw OpenUU icon inside the squircle badge
        ctx.save();
        drawRoundedRectPath(ctx, bx, by, badgeSize, badgeSize, 20);
        ctx.clip();
        ctx.drawImage(badgePm, bx, by, badgeSize, badgeSize);
        ctx.restore();
      }

      // 3. Top-right macOS-style red notification dot / badge (never overlaps bottom-right OpenUU badge)
      if (unreadCount > 0) {
        const cx = size - 40;
        const cy = 40;
        const r = 30;

        ctx.save();
        ctx.shadowColor = 'rgba(0, 0, 0, 0.35)';
        ctx.shadowBlur = 8;
        ctx.shadowOffsetY = 2;
        ctx.beginPath();
        ctx.arc(cx, cy, r + 4, 0, Math.PI * 2);
        ctx.fillStyle = '#FFFFFF';
        ctx.fill();
        ctx.restore();

        ctx.beginPath();
        ctx.arc(cx, cy, r, 0, Math.PI * 2);
        ctx.fillStyle = '#FF3B30';
        ctx.fill();

        if (unreadCount > 1) {
          const text = unreadCount > 99 ? '99+' : `${unreadCount}`;
          ctx.fillStyle = '#FFFFFF';
          ctx.font = unreadCount > 99 ? 'bold 26px sans-serif' : 'bold 34px sans-serif';
          ctx.textAlign = 'center';
          ctx.textBaseline = 'middle';
          ctx.fillText(text, cx, cy + 2);
        }
      }

      return ctx.getPixelMap(0, 0, size, size);
    } catch (_) {
      return basePm ?? badgePm;
    }
  }

  private async ensureDecodedIconAssets(): Promise<void> {
    const store = SessionStore.getInstance();

    if (this.cachedBadgePixelMap === null) {
      try {
        const mediaBytes = this.context.resourceManager.getMediaContentSync($r('app.media.app_icon').id);
        const badgeBuf = mediaBytes.buffer.slice(mediaBytes.byteOffset, mediaBytes.byteOffset + mediaBytes.byteLength);
        this.cachedBadgePixelMap = await this.decodePixelMapFromBuffer(badgeBuf, 128);
      } catch (_) {
        this.cachedBadgePixelMap = null;
      }
    }

    if (this.cachedBasePixelMap === null) {
      const b64 = store.findIconB64ForWindow(this.windowId, this.bundleId);
      if (b64.length > 0) {
        try {
          const helper = new util.Base64Helper();
          const bytes = helper.decodeSync(b64);
          if (bytes.byteLength > 0) {
            const baseBuf = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
            this.cachedBasePixelMap = await this.decodePixelMapFromBuffer(baseBuf, 256);
          }
        } catch (_) {
          this.cachedBasePixelMap = null;
        }
      }
    }
  }

  private applyDynamicDockIconAndLabel(unreadCount: number): void {
    this.currentUnreadCount = unreadCount;
    const label = this.appTitle.length > 0 ? this.appTitle : 'SoloPane Remote';
    const rawGroup = this.bundleId.length > 0 ? `openuu_${this.bundleId}` : `openuu_win_${this.windowId}`;
    const groupId = rawGroup.length > 60 ? rawGroup.substring(0, 60) : rawGroup;

    this.context.setMissionLabel(label).catch(() => {});

    this.ensureDecodedIconAssets().then(() => {
      const composited = this.compositeIconPixelMap(
        this.cachedBasePixelMap,
        this.cachedBadgePixelMap,
        this.currentUnreadCount
      );
      if (composited === null) {
        return;
      }
      // Set dedicated Dock/Shortcut-Bar icon & label on HarmonyOS PC (API 15+ normal permission)
      this.context.setAbilityInstanceInfo(label, composited, groupId).catch(() => {
        this.context.setAbilityInstanceInfo(label, composited).catch(() => {});
      });
      // Also update Mission Center / Window snapshot icon (API 22+ zero-permission)
      this.context.setMissionWindowIcon(composited).catch(() => {});
    }).catch(() => {
      // Ignore async icon failure
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    const store = SessionStore.getInstance();
    store.init(this.context);

    const pageStorage: LocalStorage = new LocalStorage();
    pageStorage.setOrCreate<number>('remoteWindowId', this.windowId);
    pageStorage.setOrCreate<string>('remoteWindowTitle', this.appTitle);

    try {
      this.winObj = windowStage.getMainWindowSync();
      store.registerIndependentWindow(
        this.windowId,
        this.winObj,
        this.context,
        (unread: number) => {
          this.applyDynamicDockIconAndLabel(unread);
        }
      );

      this.winObj.setWindowTitle(this.appTitle).catch(() => {});

      const dpr = store.densityPixels > 0 ? store.densityPixels : 2.0;
      const targetPxW = Math.max(480, Math.round(this.initialLogicalW * dpr));
      const targetPxH = Math.max(360, Math.round(this.initialLogicalH * dpr));
      this.winObj.resize(targetPxW, targetPxH).catch(() => {});

      this.winObj.on('windowSizeChange', (sz: window.Size) => {
        store.onIndependentWindowResized(this.windowId, sz.width, sz.height);
      });

      this.winObj.on('windowEvent', (ev: window.WindowEventType) => {
        if (ev === window.WindowEventType.WINDOW_ACTIVE && this.currentUnreadCount > 0) {
          store.clearWindowUnreadBadge(this.windowId);
        }
      });
    } catch (_) {
      // Ignore if running in fullscreen/tablet mode without free window chrome
    }

    try {
      windowStage.loadContent('pages/RemoteWindowPage', pageStorage, () => {
        // CRITICAL: HarmonyOS PC requires setWindowDecorVisible(false) AFTER loadContent takes effect!
        this.applyBorderlessChrome();
        setTimeout(() => {
          this.applyBorderlessChrome();
        }, 120);
        this.applyDynamicDockIconAndLabel(0);
      });
    } catch (_) {
      // Ignore loadContent errors on teardown race
    }
  }

  onWindowStageDestroy(): void {
    if (this.winObj !== null) {
      try {
        this.winObj.off('windowSizeChange');
        this.winObj.off('windowEvent');
      } catch (_) {
        // Ignore
      }
      this.winObj = null;
    }
    SessionStore.getInstance().onIndependentWindowClosed(this.windowId);
  }
}

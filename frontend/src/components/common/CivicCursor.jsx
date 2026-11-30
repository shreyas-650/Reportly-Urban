import React, { useEffect, useRef, useState } from 'react';
import { useLocation } from 'react-router-dom';
import { Award, BarChart3, Camera, ClipboardList, MapPin, Search, ShieldCheck } from 'lucide-react';

const pointerQuery = '(hover: hover) and (pointer: fine) and (prefers-reduced-motion: no-preference)';
const routeIcons = {
  accountability: BarChart3, admin: ShieldCheck, dashboard: ClipboardList, issues: Search,
  map: MapPin, officer: ShieldCheck, report: Camera, rewards: Award,
};

function CursorBadge({ pathname }) {
  const badge = useRef(null);
  const iconSlot = useRef(null);
  const FallbackIcon = routeIcons[pathname.split('/')[1]] || MapPin;

  useEffect(() => {
    const node = badge.current;
    const slot = iconSlot.current;
    const serviceIcons = pathname === '/' ? document.querySelectorAll('.service-tile svg.lucide') : [];
    let frame = 0;
    let timer;
    let point;
    let previousIcon;

    function hide() {
      cancelAnimationFrame(frame);
      frame = 0;
      clearTimeout(timer);
      node.hidden = true;
    }

    function paint() {
      frame = 0;
      const { clientX, clientY, target } = point;
      if (target.closest('input, textarea, select, [contenteditable="true"], [role="dialog"], .mapboxgl-map, .leaflet-container, canvas')) {
        hide();
        return;
      }
      const action = target.closest('a, button, .stats-card, .how-grid li');
      let icon = action?.querySelector('svg.lucide');
      if (!action && serviceIcons.length && target.closest('.city-hero')) {
        const column = Math.floor(clientX / window.innerWidth * serviceIcons.length);
        icon = serviceIcons[Math.min(serviceIcons.length - 1, Math.max(0, column))];
      }
      if (icon !== previousIcon) {
        previousIcon = icon;
        slot.replaceChildren();
        if (icon) {
          const glyph = icon.cloneNode(true);
          glyph.removeAttribute('class');
          slot.appendChild(glyph);
        }
        node.dataset.context = icon ? 'action' : 'page';
      }
      const x = Math.min(clientX + 13, window.innerWidth - 34);
      const y = Math.min(clientY + 13, window.innerHeight - 34);
      node.style.transform = `translate(${x}px, ${y}px)`;
      node.hidden = false;
      clearTimeout(timer);
      timer = setTimeout(hide, 600);
    }

    function move(event) {
      if (event.pointerType !== 'mouse' || event.buttons || !(event.target instanceof Element)) {
        hide();
        return;
      }
      point = event;
      if (!frame) frame = requestAnimationFrame(paint);
    }

    document.addEventListener('pointermove', move, { passive: true });
    document.documentElement.addEventListener('pointerleave', hide);
    document.addEventListener('pointerdown', hide);
    document.addEventListener('keydown', hide);
    window.addEventListener('blur', hide);
    return () => {
      document.removeEventListener('pointermove', move);
      document.documentElement.removeEventListener('pointerleave', hide);
      document.removeEventListener('pointerdown', hide);
      document.removeEventListener('keydown', hide);
      window.removeEventListener('blur', hide);
      hide();
    };
  }, [pathname]);

  return (
    <div className="civic-cursor" ref={badge} aria-hidden="true" hidden>
      <FallbackIcon size={16} />
      <span ref={iconSlot} />
    </div>
  );
}

export default function CivicCursor() {
  const { pathname } = useLocation();
  const [enabled, setEnabled] = useState(false);
  useEffect(() => {
    const query = window.matchMedia?.(pointerQuery);
    if (!query) return;
    const sync = () => setEnabled(query.matches);
    sync();
    query.addEventListener('change', sync);
    return () => query.removeEventListener('change', sync);
  }, []);
  return enabled ? <CursorBadge key={pathname} pathname={pathname} /> : null;
}

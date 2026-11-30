import React, { useEffect, useRef, useState } from 'react';
import { Moon, Sun } from 'lucide-react';

const preferenceKey = 'reportly-theme';

export default function ThemeToggle({ darkHeader = false }) {
  const [dark, setDark] = useState(() => document.documentElement.dataset.theme === 'dark');
  const reveal = useRef(null);

  function clearReveal() {
    const root = document.documentElement;
    reveal.current = null;
    root.classList.remove('theme-revealing');
    root.style.removeProperty('--theme-origin');
    root.style.removeProperty('--theme-radius');
  }

  function finishReveal() {
    if (!reveal.current) return;
    const { transition, theme } = reveal.current;
    document.documentElement.dataset.theme = theme;
    transition.skipTransition();
    clearReveal();
  }

  useEffect(() => {
    function syncPreference(event) {
      if (event.key !== preferenceKey && event.key !== null) return;
      finishReveal();
      const darkMode = event.newValue === 'dark';
      document.documentElement.dataset.theme = darkMode ? 'dark' : 'light';
      setDark(darkMode);
    }
    window.addEventListener('storage', syncPreference);
    return () => {
      window.removeEventListener('storage', syncPreference);
      finishReveal();
    };
  }, []);

  function toggle(event) {
    finishReveal();
    const root = document.documentElement;
    const next = root.dataset.theme !== 'dark';
    const theme = next ? 'dark' : 'light';
    setDark(next);
    try {
      localStorage.setItem(preferenceKey, theme);
    } catch {
      // The choice still applies for this visit.
    }
    if (!document.startViewTransition || !window.matchMedia?.('(prefers-reduced-motion: no-preference)').matches) {
      root.dataset.theme = theme;
      return;
    }

    const bounds = event.currentTarget.getBoundingClientRect();
    const x = bounds.left + bounds.width / 2;
    const y = bounds.top + bounds.height / 2;
    const radius = Math.hypot(Math.max(x, window.innerWidth - x), Math.max(y, window.innerHeight - y));
    root.style.setProperty('--theme-origin', `${x}px ${y}px`);
    root.style.setProperty('--theme-radius', `${Math.ceil(radius)}px`);
    root.classList.add('theme-revealing');

    const transition = document.startViewTransition(() => {
      if (reveal.current?.transition === transition) root.dataset.theme = theme;
    });
    reveal.current = { transition, theme };
    // A second activation can skip the snapshot before it is ready.
    transition.ready.catch(() => {});
    transition.finished.then(() => {
      if (reveal.current?.transition === transition) clearReveal();
    });
  }

  const colors = darkHeader
    ? 'text-slate-300 hover:bg-slate-800 hover:text-white'
    : 'text-slate-600 hover:bg-slate-100 hover:text-slate-900';
  return (
    <button
      type="button"
      aria-label="Dark mode"
      aria-pressed={dark}
      title={dark ? 'Switch to light mode' : 'Switch to dark mode'}
      onClick={toggle}
      className={`inline-flex h-10 w-10 shrink-0 items-center justify-center rounded-full transition-colors focus-visible:outline focus-visible:outline-2 focus-visible:outline-blue-400 ${colors}`}
    >
      <span className="theme-icons" aria-hidden="true">
        <Moon size={17} strokeWidth={1.8} />
        <Sun size={17} strokeWidth={1.8} />
      </span>
    </button>
  );
}

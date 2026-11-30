import React, { useEffect, useRef, useState } from 'react';
import { Moon, Sun } from 'lucide-react';

const preferenceKey = 'reportly-theme';

export default function ThemeToggle({ darkHeader = false }) {
  const [dark, setDark] = useState(() => document.documentElement.dataset.theme === 'dark');
  const finishTransition = useRef(null);

  function apply(darkMode) {
    document.documentElement.dataset.theme = darkMode ? 'dark' : 'light';
    setDark(darkMode);
  }

  useEffect(() => {
    function syncPreference(event) {
      if (event.key === preferenceKey || event.key === null) apply(event.newValue === 'dark');
    }
    window.addEventListener('storage', syncPreference);
    return () => {
      window.removeEventListener('storage', syncPreference);
      window.clearTimeout(finishTransition.current);
      document.documentElement.classList.remove('theme-switching');
    };
  }, []);

  function toggle() {
    const next = !dark;
    if (window.matchMedia?.('(prefers-reduced-motion: no-preference)').matches) {
      const root = document.documentElement;
      root.classList.add('theme-switching');
      window.clearTimeout(finishTransition.current);
      finishTransition.current = window.setTimeout(() => root.classList.remove('theme-switching'), 450);
    }
    apply(next);
    try {
      localStorage.setItem(preferenceKey, next ? 'dark' : 'light');
    } catch {
      // The choice still applies for this visit.
    }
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

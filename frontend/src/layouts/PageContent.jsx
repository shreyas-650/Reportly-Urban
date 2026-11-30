import React, { useLayoutEffect, useRef } from 'react';
import { Outlet } from 'react-router-dom';

// Sections, articles and the existing card surfaces are the units of motion.
// A page can mark individual groups with data-reveal for custom choreography.
const surfaces = 'section:not(.grid), article, :is(div, aside, form).border:is(.rounded-2xl, .rounded-3xl)';
const candidates = `[data-reveal], :is(${surfaces}):not([data-custom-reveals] *)`;
const excluded = '.fixed, .sticky, dialog, [role="dialog"], [role="alert"], [aria-live], [aria-busy="true"], .animate-pulse, .mapboxgl-map';

export default function PageContent({ children, className }) {
  const mainRef = useRef(null);

  useLayoutEffect(() => {
    if (!window.IntersectionObserver) return;
    const main = mainRef.current;
    const observer = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        if (entry.target.dataset.scrollReveal !== 'pending') continue;
        // A long table may never fit 15% of its height in the viewport.
        const tall = entry.boundingClientRect.height * 0.15 > entry.rootBounds?.height;
        if (entry.isIntersecting && (tall || entry.intersectionRatio >= 0.15)) {
          entry.target.dataset.scrollReveal = 'entered';
          observer.unobserve(entry.target);
        }
      }
    }, { threshold: [0, 0.15] });

    function register(element) {
      if (element.hasAttribute('data-scroll-reveal') || element.closest(excluded)) return;
      if (element.parentElement?.closest('[data-scroll-reveal]')) return;
      element.dataset.scrollReveal = 'pending';
      observer.observe(element);
    }

    function scan(root) {
      if (!(root instanceof HTMLElement) || root.closest(excluded)) return;
      if (root.matches(candidates)) register(root);
      if (!root.closest('[data-scroll-reveal]')) root.querySelectorAll(candidates).forEach(register);
    }

    function release(element) {
      observer.unobserve(element);
      delete element.dataset.scrollReveal;
    }

    function showOnFocus(event) {
      const panel = event.target.closest('[data-scroll-reveal]');
      if (panel) {
        observer.unobserve(panel);
        panel.dataset.scrollReveal = 'visible';
      }
    }

    scan(main);
    // Route navigation and asynchronous results can insert panels after mount.
    const changes = new MutationObserver((records) => {
      for (const record of records) {
        for (const node of record.removedNodes) {
          if (!(node instanceof HTMLElement) || main.contains(node)) continue;
          if (node.hasAttribute('data-scroll-reveal')) release(node);
          node.querySelectorAll('[data-scroll-reveal]').forEach(release);
        }
        for (const node of record.addedNodes) {
          if (main.contains(node)) scan(node);
        }
      }
    });
    changes.observe(main, { childList: true, subtree: true });
    main.addEventListener('focusin', showOnFocus);
    return () => {
      changes.disconnect();
      observer.disconnect();
      main.removeEventListener('focusin', showOnFocus);
      main.querySelectorAll('[data-scroll-reveal]').forEach(release);
    };
  }, []);

  return <main ref={mainRef} className={className}>{children ?? <Outlet />}</main>;
}

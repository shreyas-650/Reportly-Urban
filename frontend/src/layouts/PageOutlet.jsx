import React, { Suspense } from 'react';
import { Outlet } from 'react-router-dom';

export default function PageOutlet() {
  return (
    <Suspense fallback={<p role="status" className="p-8 text-center text-slate-600">Loading page…</p>}>
      <Outlet />
    </Suspense>
  );
}

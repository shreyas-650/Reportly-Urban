import React from 'react';
import PageOutlet from './PageOutlet';
import Navbar from '../components/common/Navbar';
import Footer from '../components/common/Footer';

export default function MainLayout({ children }) {
  return (
    <div className="portal-shell flex flex-col min-h-screen text-slate-900 font-sans">
      <a href="#main-content" className="skip-link">Skip to content</a>
      <Navbar />
      <main id="main-content" tabIndex={-1} className="flex-1 min-w-0">
        {children ?? <PageOutlet />}
      </main>
      <Footer />
    </div>
  );
}

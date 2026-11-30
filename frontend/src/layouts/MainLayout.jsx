import React from 'react';
import { useMatch } from 'react-router-dom';
import PageContent from './PageContent';
import Navbar from '../components/common/Navbar';
import Footer from '../components/common/Footer';

export default function MainLayout({ children }) {
  const isHome = useMatch('/');
  return (
    <div className={`flex flex-col min-h-screen text-slate-900 font-sans ${isHome ? 'bg-white' : 'bg-slate-50'}`}>
      <Navbar />
      <PageContent className="flex-1 bg-slate-50">{children}</PageContent>
      <Footer />
    </div>
  );
}

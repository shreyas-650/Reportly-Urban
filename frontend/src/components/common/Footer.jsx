import React from 'react';
import { Link } from 'react-router-dom';
import { useAuth } from '../../context/AuthContext';

export default function Footer() {
  const { isAuthenticated, isCitizen } = useAuth();
  const canReportIssue = !isAuthenticated || isCitizen;
  const canAccessCitizenDashboard = !isAuthenticated || isCitizen;
  return (
    <footer className="border-t border-slate-200 bg-white text-sm leading-6 text-slate-700">
      <div className="max-w-7xl mx-auto px-5 sm:px-8">
        <div className="flex flex-col gap-4 border-b border-slate-200 py-7 sm:flex-row sm:items-center sm:justify-between">
          <Link to="/" className="self-start sm:self-auto">
            <img src="/logo.png" alt="Reportly Urban home" className="brand-logo h-9 w-auto" />
          </Link>
          <p className="max-w-md text-slate-600">Report a civic issue, follow its progress, and verify the repair.</p>
        </div>
        <div className="grid gap-8 py-8 sm:grid-cols-2 md:grid-cols-3 lg:gap-16">
          {/* Quick Navigation */}
          <div>
            <h4 className="mb-3 text-base font-semibold text-slate-900">
              Citizen Portal
            </h4>
            <ul className="space-y-1.5">
              <li>
                <Link to="/" className="text-blue-700 hover:underline underline-offset-4">
                  Home Overview
                </Link>
              </li>
              <li>
                <Link to="/accountability" className="text-blue-700 hover:underline underline-offset-4">
                  Public Accountability
                </Link>
              </li>
              {canReportIssue && (
                <li>
                  <Link to="/report" className="text-blue-700 hover:underline underline-offset-4">
                    Submit Grievance
                  </Link>
                </li>
              )}
              <li>
                <Link to="/issues" className="text-blue-700 hover:underline underline-offset-4">
                  Explore Reported Issues
                </Link>
              </li>
              <li>
                <Link to="/map" className="text-blue-700 hover:underline underline-offset-4">
                  Public Issue Map
                </Link>
              </li>
              {canAccessCitizenDashboard && (
                <li>
                  <Link to="/dashboard" className="text-blue-700 hover:underline underline-offset-4">
                    My Grievance Dashboard
                  </Link>
                </li>
              )}
            </ul>
          </div>

          {/* Issue Categories */}
          <div>
            <h4 className="mb-3 text-base font-semibold text-slate-900">
              Civic Divisions
            </h4>
            <ul className="space-y-1.5">
              <li>Roads & Infrastructure (PWD)</li>
              <li>Solid Waste Management</li>
              <li>Electrical & Lighting Board</li>
              <li>Water Supply & Sewerage Board</li>
              <li>Stormwater & Flood Abatement</li>
            </ul>
          </div>

          <section className="sm:col-span-2 md:col-span-1" aria-labelledby="footer-helplines">
            <h4 id="footer-helplines" className="mb-3 text-base font-semibold text-slate-900">Emergency helplines</h4>
            <dl className="max-w-sm divide-y divide-slate-200">
              {[
                ['Municipal Control Room', '1912'],
                ['Disaster Management', '1077'],
                ['Water Supply Emergency', '1916'],
              ].map(([service, number]) => (
                <div key={service} className="flex justify-between gap-3 py-1.5 first:pt-0">
                  <dt>{service}</dt>
                  <dd className="font-semibold tabular-nums text-slate-900">{number}</dd>
                </div>
              ))}
            </dl>
            <p className="mt-3 text-sm text-slate-600">
              For life-threatening emergencies, call <strong className="text-slate-900">112</strong>.
            </p>
          </section>
        </div>

        {/* Bottom Bar */}
        <div className="flex flex-wrap items-center justify-between gap-x-6 gap-y-2 border-t border-slate-200 py-5 text-xs text-slate-600">
          <p>© {new Date().getFullYear()} Reportly Urban Platform</p>
          <div className="flex flex-wrap gap-x-4 gap-y-1">
            <span>Privacy Charter</span>
            <span>Citizen Rights</span>
            <span>Municipal Bylaws</span>
          </div>
        </div>
      </div>
    </footer>
  );
}

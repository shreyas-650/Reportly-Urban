import React, { lazy, useEffect } from 'react';
import { BrowserRouter, Routes, Route, useLocation } from 'react-router-dom';
import CivicCursor from './components/common/CivicCursor';
import MainLayout from './layouts/MainLayout';
import HomePage from './pages/HomePage';
import ProtectedRoute from './components/common/ProtectedRoute';
import AdminLayout from './layouts/AdminLayout';
import { ComplaintProvider } from './context/ComplaintContext';
import { AuthProvider } from './context/AuthContext';

// Download each workspace and its dependencies when the route opens.
const ReportIssuePage = lazy(() => import('./pages/ReportIssuePage'));
const PublicMapPage = lazy(() => import('./pages/PublicMapPage'));
const IssueDetailsPage = lazy(() => import('./pages/IssueDetailsPage'));
const AdminComplaintsPage = lazy(() => import('./pages/admin/AdminComplaintsPage'));
const AdminComplaintDetailsPage = lazy(() => import('./pages/admin/AdminComplaintDetailsPage'));
const OfficerComplaintDetailsPage = lazy(() => import('./pages/officer/OfficerComplaintDetailsPage'));
const AccountabilityDashboardPage = lazy(() => import('./pages/AccountabilityDashboardPage'));
const ExploreIssuesPage = lazy(() => import('./pages/ExploreIssuesPage'));
const PublicComplaintDetailsPage = lazy(() => import('./pages/PublicComplaintDetailsPage'));
const CitizenDashboard = lazy(() => import('./pages/CitizenDashboard'));
const CitizenRewardsPage = lazy(() => import('./pages/CitizenRewardsPage'));
const AccessDeniedPage = lazy(() => import('./pages/AccessDeniedPage'));
const AdminOverviewPage = lazy(() => import('./pages/admin/AdminOverviewPage'));
const AdminDepartmentsPage = lazy(() => import('./pages/admin/AdminDepartmentsPage'));
const AdminOfficersPage = lazy(() => import('./pages/admin/AdminOfficersPage'));
const AdminEscalationsPage = lazy(() => import('./pages/admin/AdminEscalationsPage'));
const AdminDisputedComplaintsPage = lazy(() => import('./pages/admin/AdminDisputedComplaintsPage'));
const AdminDuplicatesPage = lazy(() => import('./pages/admin/AdminDuplicatesPage'));
const AdminScreeningQueuePage = lazy(() => import('./pages/admin/AdminScreeningQueuePage'));
const AdminAccuracyAppealsPage = lazy(() => import('./pages/admin/AdminAccuracyAppealsPage'));
const AdminRewardsPage = lazy(() => import('./pages/admin/AdminRewardsPage'));
const AdminSlaRulesPage = lazy(() => import('./pages/admin/AdminSlaRulesPage'));
const OfficerNotificationsPage = lazy(() => import('./pages/officer/OfficerNotificationsPage'));

function ScrollToTop() {
  const { pathname } = useLocation();

  useEffect(() => {
    window.scrollTo(0, 0);
  }, [pathname]);

  return null;
}

export default function App() {
  return (
    <AuthProvider>
      <ComplaintProvider>
        <BrowserRouter>
          <ScrollToTop />
          <CivicCursor />
          <Routes>
            <Route path="/" element={<MainLayout />}>
              {/* Public Routes */}
              <Route index element={<HomePage />} />
              <Route path="accountability" element={<AccountabilityDashboardPage />} />
              <Route
                path="report"
                element={
                  <ProtectedRoute allowedRoles={['citizen']} strictRoleMatch={true}>
                    <ReportIssuePage />
                  </ProtectedRoute>
                }
              />
              <Route path="issues" element={<ExploreIssuesPage />} />
              <Route path="issues/:reference" element={<PublicComplaintDetailsPage />} />
              <Route path="map" element={<PublicMapPage />} />
              <Route path="access-denied" element={<AccessDeniedPage />} />

              {/* Protected Citizen Routes */}
              <Route
                path="dashboard"
                element={
                  <ProtectedRoute allowedRoles={['citizen']} strictRoleMatch={true}>
                    <CitizenDashboard />
                  </ProtectedRoute>
                }
              />
              <Route
                path="dashboard/issues/:id"
                element={
                  <ProtectedRoute allowedRoles={['citizen', 'admin']}>
                    <IssueDetailsPage />
                  </ProtectedRoute>
                }
              />
              <Route
                path="rewards"
                element={
                  <ProtectedRoute allowedRoles={['citizen']} strictRoleMatch={true}>
                    <CitizenRewardsPage />
                  </ProtectedRoute>
                }
              />

              {/* Protected Officer Routes */}
              <Route
                path="officer"
                element={
                  <ProtectedRoute allowedRoles={['officer']} requireActiveOfficer={true}>
                    <OfficerNotificationsPage />
                  </ProtectedRoute>
                }
              />
              <Route
                path="officer/complaints/:id"
                element={
                  <ProtectedRoute allowedRoles={['officer']} requireActiveOfficer={true}>
                    <OfficerComplaintDetailsPage />
                  </ProtectedRoute>
                }
              />
            </Route>

            {/* Protected Admin Routes (Phase 4.1 Scaffolding) */}
            <Route
              path="admin"
              element={
                <ProtectedRoute allowedRoles={['admin']}>
                  <AdminLayout />
                </ProtectedRoute>
              }
            >
              <Route index element={<AdminOverviewPage />} />
              <Route path="complaints" element={<AdminComplaintsPage />} />
              <Route path="complaints/:id" element={<AdminComplaintDetailsPage />} />
              <Route path="departments" element={<AdminDepartmentsPage />} />
              <Route path="officers" element={<AdminOfficersPage />} />
              <Route path="escalations" element={<AdminEscalationsPage />} />
              <Route path="disputes" element={<AdminDisputedComplaintsPage />} />
              <Route path="duplicates" element={<AdminDuplicatesPage />} />
              <Route path="screening" element={<AdminScreeningQueuePage />} />
              <Route path="ai-accuracy" element={<AdminAccuracyAppealsPage />} />
              <Route path="rewards" element={<AdminRewardsPage />} />
              <Route path="sla-rules" element={<AdminSlaRulesPage />} />
            </Route>

            {/* 404 Route */}
            <Route
              path="*"
              element={
                <MainLayout>
                  <div className="max-w-xl mx-auto px-4 py-20 text-center">
                    <h1 className="text-4xl font-extrabold text-slate-900 mb-2">404</h1>
                    <p className="text-sm text-slate-600 mb-6">The page you are looking for does not exist.</p>
                    <a href="/" className="inline-flex px-4 py-2 bg-blue-600 text-white rounded-lg text-sm font-semibold hover:bg-blue-700">
                      Return to Home
                    </a>
                  </div>
                </MainLayout>
              }
            />
          </Routes>
        </BrowserRouter>
      </ComplaintProvider>
    </AuthProvider>
  );
}

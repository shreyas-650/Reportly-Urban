import React from 'react';
import { Building2, Construction, Droplets, LampWallDown, Trash2, Waves } from 'lucide-react';

const services = {
  potholes: { icon: Construction, label: 'Road damage' },
  garbage: { icon: Trash2, label: 'Waste collection' },
  streetlights: { icon: LampWallDown, label: 'Streetlights' },
  water_leakage: { icon: Droplets, label: 'Water leaks' },
  drainage: { icon: Waves, label: 'Drainage' },
  public_infrastructure: { icon: Building2, label: 'Public spaces' },
};

export default function IssueCategoryCard({ category, onClick }) {
  const { icon: Icon, label } = services[category.id];
  return (
    <button type="button" className={`service-tile service-${category.id}`} onClick={() => onClick(category.id)}>
      <span className="service-icon"><Icon size={24} strokeWidth={1.7} aria-hidden="true" /></span>
      <span>{label}</span>
    </button>
  );
}

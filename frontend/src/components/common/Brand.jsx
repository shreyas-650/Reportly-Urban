import React from 'react';
import { MapPin } from 'lucide-react';

export function BrandMark() {
  return <span className="brand-mark" aria-hidden="true"><MapPin size={22} /></span>;
}

export default function Brand() {
  return <span className="portal-brand"><BrandMark /><span>Reportly <b>Urban</b></span></span>;
}

import React from 'react';

export default function ScrollReveal({ as: Element = 'div', delay = 0, children, ...props }) {
  return (
    <Element
      {...props}
      data-reveal=""
      style={{ '--reveal-delay': `${delay}ms` }}
    >
      {children}
    </Element>
  );
}

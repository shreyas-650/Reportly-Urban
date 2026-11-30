import colors from 'tailwindcss/colors.js';

const interfaceFont = [
  '"Segoe UI Variable Text"', 'Inter', '"Segoe UI"', 'system-ui', 'sans-serif',
];

const harborBlue = {
  50: '#edf6f8',
  100: '#d7ebef',
  200: '#b1d8e1',
  300: '#84bdcc',
  400: '#4d9aad',
  500: '#297e93',
  600: '#17647a',
  700: '#104f63',
  800: '#123f50',
  900: '#123342',
  950: '#0b222d',
};

const slate = {
  50: '#f5f7f8', 100: '#eaf0f2', 200: '#d7e1e5', 300: '#b7c6ce',
  400: '#81939f', 500: '#5b6f7d', 600: '#435967', 700: '#344a58',
  800: '#243a48', 900: '#172e3d', 950: '#0f212c',
};

// Theme backgrounds, text and borders independently so white button labels
// and strong action colors keep their contrast in both appearances.
const nightColors = {};
function themed(name, light, dark) {
  const rgb = hex => hex.match(/[a-f0-9]{2}/gi).map(pair => parseInt(pair, 16)).join(' ');
  nightColors[`--${name}`] = rgb(dark);
  return `rgb(var(--${name}, ${rgb(light)}) / <alpha-value>)`;
}

function shades(role, family, palette, overrides) {
  return Object.fromEntries(Object.entries(overrides).map(([shade, dark]) => [
    shade, themed(`${role}-${family}-${shade}`, palette[shade], dark),
  ]));
}

const backgroundColor = {
  white: themed('surface', '#ffffff', '#172a35'),
  slate: shades('bg', 'slate', slate, {
    50: '#101f29', 100: '#213541', 200: '#2e4552', 300: '#405965',
  }),
};
const textColor = {
  slate: shades('text', 'slate', slate, {
    400: '#a3b6c0', 500: '#b2c2ca', 600: '#c1d0d7',
    700: '#d2dee3', 800: '#e1eaef', 900: '#f1f6f8', 950: '#ffffff',
  }),
};
const borderColor = {
  slate: shades('line', 'slate', slate, { 100: '#304551', 200: '#405663', 300: '#637b88' }),
};

const accents = { blue: harborBlue, teal: colors.teal, emerald: colors.emerald,
  amber: colors.amber, orange: colors.orange, red: colors.red, rose: colors.rose,
  purple: colors.purple, indigo: colors.indigo };
for (const [name, palette] of Object.entries(accents)) {
  backgroundColor[name] = shades('bg', name, palette, { 50: palette[950], 100: palette[900] });
  textColor[name] = shades('text', name, palette, {
    500: palette[300], 600: palette[300], 700: palette[200],
    800: palette[200], 900: palette[100], 950: palette[100],
  });
  borderColor[name] = shades('line', name, palette, {
    100: palette[900], 200: palette[800], 300: palette[700],
  });
}

/** @type {import('tailwindcss').Config} */
export default {
  content: [
    './index.html',
    './src/**/*.{js,ts,jsx,tsx}',
  ],
  theme: {
    extend: {
      fontFamily: {
        sans: interfaceFont,
        display: interfaceFont,
      },
      colors: {
        blue: harborBlue,
        civic: harborBlue,
        slate,
      },
      backgroundColor,
      textColor,
      borderColor,
      divideColor: borderColor,
      placeholderColor: textColor,
      borderRadius: {
        xl: '0.625rem',
        '2xl': '0.875rem',
        '3xl': '1.125rem',
      },
    },
  },
  plugins: [
    function interfaceTypography({ addBase }) {
      addBase({
        ':root[data-theme="dark"]': { ...nightColors, colorScheme: 'dark' },
        'body.font-sans :where(button, input, select, textarea)': { fontFamily: 'inherit' },
        'h1, h2': { textWrap: 'balance' },
      });
    },
  ],
}

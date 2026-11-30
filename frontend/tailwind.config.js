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
  white: themed('surface', '#ffffff', '#2c2c2c'),
  slate: shades('bg', 'slate', slate, {
    50: '#191919', 100: '#2d2d2d', 200: '#383838', 300: '#484848',
    400: '#686868', 500: '#707070', 600: '#555555', 700: '#434343',
    800: '#353535', 900: '#202020', 950: '#151515',
  }),
};
const textColor = {
  slate: shades('text', 'slate', slate, {
    200: '#e1e1e1', 300: '#cecece', 400: '#ababab', 500: '#b6b6b6',
    600: '#c4c4c4', 700: '#d6d6d6', 800: '#e6e6e6', 900: '#f5f5f5', 950: '#ffffff',
  }),
};
const borderColor = {
  slate: shades('line', 'slate', slate, {
    100: '#373737', 200: '#494949', 300: '#747474',
    600: '#606060', 700: '#484848', 800: '#393939',
  }),
};

const accents = { blue: harborBlue, teal: colors.teal, emerald: colors.emerald,
  amber: colors.amber, orange: colors.orange, red: colors.red, rose: colors.rose,
  purple: colors.purple, indigo: colors.indigo };
for (const [name, palette] of Object.entries(accents)) {
  // Use a muted blue accent on charcoal while preserving each status color.
  const night = name === 'blue' ? colors.slate : palette;
  backgroundColor[name] = shades('bg', name, palette, {
    50: night[950], 100: night[900],
    ...(name === 'blue' && { 500: '#53657b', 600: '#485a70', 700: '#384a60' }),
  });
  textColor[name] = shades('text', name, palette, {
    500: night[300], 600: night[300], 700: night[200],
    800: night[200], 900: night[100], 950: night[100],
  });
  borderColor[name] = shades('line', name, palette, {
    100: night[900], 200: night[800], 300: night[700],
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

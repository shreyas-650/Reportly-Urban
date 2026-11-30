const civicBlue = {
  50: '#f0f3ff', 100: '#e2e8ff', 200: '#c7d2ff', 300: '#a6b7ff',
  400: '#859aff', 500: '#5266e8', 600: '#334bdd', 700: '#293cba',
  800: '#253391', 900: '#222e6b', 950: '#141c49',
};

/** @type {import('tailwindcss').Config} */
export default {
  content: [
    "./index.html",
    "./src/**/*.{js,ts,jsx,tsx}",
  ],
  theme: {
    extend: {
      fontFamily: {
        sans: ['"Google Sans"', '"Product Sans"', '-apple-system', 'BlinkMacSystemFont', 'sans-serif'],
        mono: ['"Google Sans"', 'sans-serif'],
        display: ['"Google Sans"', 'sans-serif'],
      },
      colors: {
        blue: civicBlue,
        civic: civicBlue,
        slate: {
          50: '#f5f7fd', 100: '#ebeff8', 200: '#d9dfef', 300: '#c0cadf',
          400: '#8c9bb7', 500: '#606e8a', 600: '#4c5b79', 700: '#374563',
          800: '#253354', 900: '#152347', 950: '#0f1935',
        },
      }
    },
  },
  plugins: [],
}

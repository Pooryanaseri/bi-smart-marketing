'use client';
import {useEffect} from 'react';
export default function HubSections(){
  useEffect(()=>{
    function reveal(){
      const node=document.getElementById(location.hash.slice(1));
      if (!node) return;
      const target=node.matches('section')?node.querySelector(':scope > details'):node.closest('details');
      if(target instanceof HTMLDetailsElement){
        target.open=true;
        node.scrollIntoView({block:'start'});
      }
    }
    reveal();
    window.addEventListener('hashchange',reveal);
    return ()=>window.removeEventListener('hashchange',reveal);
  },[]);
  return null;
}

import type { MetadataRoute } from 'next';
import manifest from '../manifest';
export default function posManifest():MetadataRoute.Manifest {
  return {...manifest(),id:'/pos',name:'صندوق کیمیا',short_name:'صندوق کیمیا',start_url:'/pos',scope:'/pos',shortcuts:[]};
}
